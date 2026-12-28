package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.Position
import std.collection.*

struct JsProviderEntry {
    JsProviderEntry(let function: FuncDecl, let operation: String, let name: String,
        let objectResult: Bool, let objectParams: Array<Bool>, let mapped: Bool) {}
}

let tokenProperty = "__cj_wasm_js_handle"
private let tokenField = "__cj_wasm_js_token"

func makeManaged(d: Decl): Unit {
    d.DisableAttr(Attribute.FOREIGN)
    d.DisableAttr(Attribute.C)
    d.DisableAttr(Attribute.ABSTRACT)
    var i = d.modifiers.size
    while (i > 0) {
        i--
        if (d.modifiers[i].modifier == TokenKind.FOREIGN) { d.modifiers.remove(at: i) }
    }
}

// Only the C ABI declarations traffic in numeric tokens. User code keeps its
// nominal type and ordinary method/property dispatch, including interface calls.
class JsForeignBridges {
    let entries = HashMap<Decl, ArrayList<JsProviderEntry>>()
    private let generated = HashSet<Decl>()
    let handleImports = HashMap<FuncDecl,String>()
    // Bridging precedes type checking and has no diagnostics; Resolve reports these on the declaration.
    let problems = HashMap<Decl,String>()

    func isGenerated(d: Decl): Bool { return generated.contains(d) }

    private func check<T>(owner: Decl, fallback: T, action: () -> T): T {
        try { return action() } catch (e: IllegalArgumentException) {
            if (!problems.contains(owner)) { problems.add(owner, e.message) }
            return fallback
        }
    }

    // The property access selected by a member annotation, or None for an ordinary method.
    private func memberAccess(owner: Decl, info: WasmJsAnnotationInfo, f: FuncDecl): ?String {
        return check<?String>(owner, None, { =>
            checkBridgedSignature(f)
            functionAccess(info, f).map { read =>
                jsRequire(!f.TestAttr(Attribute.STATIC), "property access requires an instance member: " + f.identifier.Val())
                if (read) { "get-property" } else { "set-property" }
            }
        })
    }

    func prepare(pkg: Package): Unit {
        let proxies = HashMap<String, String>()
        for (file in pkg.files) {
            for (d in file.decls where d.TestAttr(Attribute.JS_IMPORT) && d is ClassLikeDecl) {
                let name = d.identifier.Val()
                proxies.add(name, if (d is InterfaceDecl) { "__cj_wasm_proxy_" + name } else { name })
            }
        }
        if (proxies.isEmpty()) { return }
        let hooks = pkg.files[0]
        let retain = wasmForeignFunc("__cj_wasm_host_retain",
            ArrayList<FuncParam>([CreateFuncParam("h", PrimitiveType("UInt32"), None, None)]),
            PrimitiveType("UInt32"), hooks.begin)
        let release = wasmForeignFunc("__cj_wasm_host_release",
            ArrayList<FuncParam>([CreateFuncParam("h", PrimitiveType("UInt32"), None, None)]),
            PrimitiveType("Unit"), hooks.begin)
        let keep = wasmFunc("__cj_wasm_keep",
            ArrayList<FuncParam>([CreateFuncParam("h", PrimitiveType("UInt32"), None, None)]),
            PrimitiveType("UInt32"),
            ArrayList<Node>([wasmUnsafeBlock(ArrayList<Node>([
                wasmCallName("__cj_wasm_host_retain", [CreateRefExpr("h")])
            ]))]),
            hooks.begin)
        for (f in [retain, release, keep]) {
            if (f.TestAttr(Attribute.FOREIGN)) {
                f.EnableAttr(Attribute.C)
                f.EnableAttr(Attribute.JS_IMPORT)
                f.funcBody.getOrThrow().EnableAttr(Attribute.C)
                handleImports.add(f, f.identifier.Val().replace("__cj_wasm_", "cjw_"))
                generated.add(f)
            }
            attachJsDecl(f, hooks, pkg.fullPackageName)
            hooks.decls.add(f)
        }
        for (file in pkg.files) {
            let added = ArrayList<Decl>()
            for (d in file.decls where d.TestAttr(Attribute.JS_IMPORT)) {
                let members = ArrayList<JsProviderEntry>()
                if (let Some(owner) <- (d as ClassLikeDecl)) {
                    let name = owner.identifier.Val()
                    let iface = owner is InterfaceDecl
                    let cls = proxies[name]
                    let hasDispose = owner.GetMemberDecls().toArray().any { m => m.identifier.Val() == "dispose" }
                    let disposeName = if (hasDispose) { "__cj_wasm_dispose" } else { "dispose" }
                    let holder = buildForeignSupportClass(cls, if (iface) { Some(name) } else { None }, disposeName, owner.begin)
                    let target = if (iface) { holder } else { (owner as ClassDecl).getOrThrow() }
                    let originals = owner.GetMemberDecls().toArray()
                    if (iface) {
                        added.add(holder)
                        for (source in holder.GetMemberDecls() where source.identifier.Val() == disposeName) {
                            let dispose = (ASTCloner.Clone(source) as FuncDecl).getOrThrow()
                            dispose.funcBody.getOrThrow().body = None
                            dispose.funcBody.getOrThrow().parentClassLike = owner
                            dispose.EnableAttr(Attribute.ABSTRACT)
                            dispose.outerDecl = owner
                            owner.GetMemberDecls().add(dispose)
                        }
                        let signature = PropDecl()
                        signature.identifier = SrcIdentifier(tokenProperty)
                        signature.typeNode = PrimitiveType("UInt32")
                        signature.outerDecl = owner
                        signature.EnableAttr(Attribute.PUBLIC)
                        signature.EnableAttr(Attribute.ABSTRACT)
                        // Type checking adds the getter of every abstract property. A second one here would
                        // leave calls bound to a getter that has no vtable slot.
                        owner.GetMemberDecls().add(signature)
                    } else {
                        for (m in holder.GetMemberDecls()) {
                            m.outerDecl = target
                            if (let Some(fd) <- (m as FuncDecl) && let Some(fb) <- fd.funcBody) {
                                fb.parentClassLike = target
                            }
                            target.GetMemberDecls().add(m)
                        }
                    }
                    for (original in originals) {
                        let m = if (iface) { (ASTCloner.Clone(original) as Decl).getOrThrow() } else { original }
                        m.outerDecl = target
                        makeManaged(m)
                        let info = annotation(original)
                        let memberName = info.name ?? m.identifier.Val()
                        if (iface) { m.EnableAttr(Attribute.PUBLIC); target.GetMemberDecls().add(m) }
                        if (let Some(f) <- (m as FuncDecl)) {
                            let ctor = f.TestAttr(Attribute.CONSTRUCTOR)
                            let stat = f.TestAttr(Attribute.STATIC)
                            let mapped = memberAccess(d, info, f)
                            let op = if (let Some(access) <- mapped) { access } else if (ctor) { "construct" } else if (stat) {
                                "static-method:" + (annotation(owner).name ?? name)
                            } else { "method" }
                            install(pkg, d, f, op, if (ctor) { annotation(owner).name ?? name } else { memberName },
                                proxies, members, added, mapped: mapped.isSome())
                        } else if (let Some(propertyDecl) <- (m as PropDecl)) {
                            let mapped = accessesProperty(info)
                            check<Unit>(d, (), { =>
                                checkVariableAccess(info, propertyDecl.isVar, propertyDecl.identifier.Val())
                                jsRequire(!isLocalType(propertyDecl.typeNode) && !propertyDecl.TestAttr(Attribute.STATIC),
                                    "unsupported local or static property " + propertyDecl.identifier.Val())
                            })
                            InsertPropGetterSignature(propertyDecl, Attribute.COMPILER_ADD)
                            let get = propertyDecl.getters[0]
                            get.funcBody.getOrThrow().retType = ASTCloner.Clone(propertyDecl.typeNode.getOrThrow()) as Type
                            install(pkg, d, get, "get-property", memberName, proxies, members, added, mapped: mapped)
                            if (propertyDecl.isVar) {
                                InsertPropSetterSignature(propertyDecl, Attribute.COMPILER_ADD)
                                let set = propertyDecl.setters[0]
                                let value = set.funcBody.getOrThrow().paramLists[0].params[0]
                                value.typeNode = ASTCloner.Clone(propertyDecl.typeNode.getOrThrow()) as Type
                                value.identifier = SrcIdentifier("value")
                                install(pkg, d, set, "set-property", memberName, proxies, members, added, mapped: mapped)
                            }
                        }
                    }
                    makeManaged(owner)
                    attachJsDecl(owner, file, pkg.fullPackageName)
                    entries.add(owner, members)
                } else if (let Some(f) <- (d as FuncDecl)) {
                    let body = f.funcBody.getOrThrow()
                    let needsProxy = body.retType.map({ t => proxies.contains(t.ToString()) }) ?? false
                    if (!needsProxy && !body.paramLists[0].params.toArray().any { p =>
                        p.typeNode.map({ t => proxies.contains(t.ToString()) }) ?? false
                    }) { continue }
                    let info = annotation(d)
                    let access = check<?Bool>(d, None, { => checkBridgedSignature(f); functionAccess(info, f) })
                    let op = access.map({ read => if (read) { "read" } else { "write" } }) ?? "call"
                    install(pkg, d, f, op, info.name ?? d.identifier.Val(), proxies, members, added, mapped: access.isSome())
                    entries.add(d, members)
                }
            }
            for (decl in added) { file.decls.add(decl); attachJsDecl(decl, file, pkg.fullPackageName) }
        }
    }

    private func install(pkg: Package, owner: Decl, f: FuncDecl, op: String, name: String,
        proxies: HashMap<String,String>, members: ArrayList<JsProviderEntry>, added: ArrayList<Decl>, mapped!: Bool = false): Unit {
        let body = f.funcBody.getOrThrow()
        let params = ArrayList<FuncParam>()
        let args = ArrayList<FuncArg>()
        let objects = ArrayList<Bool>()
        if (["method","get-property","set-property"].contains(op)) {
            // Preserve the usual manifest label unless a source parameter already owns it.
            let collision = body.paramLists[0].params.toArray().any { p => p.identifier.Val() == "receiver" }
            let label = if (collision) { "$receiver" } else { "receiver" }
            params.add(CreateFuncParam(label, PrimitiveType("UInt32"), None, None))
            args.add(CreateFuncArg(CreateRefExpr(tokenField)))
            objects.add(true)
        }
        for (p in body.paramLists[0].params) {
            let t = p.typeNode.getOrThrow()
            let obj = proxies.contains(t.ToString())
            let pt: Type = if (obj) { PrimitiveType("UInt32") } else { (ASTCloner.Clone(t) as Type).getOrThrow() }
            params.add(CreateFuncParam(p.identifier.Val(), pt, None, None))
            let arg = CreateRefExpr(p, f)
            arg.begin = f.end
            arg.end = f.end
            args.add(CreateFuncArg(if (obj) { CreateMemberAccess(arg, tokenProperty) } else { arg }))
            objects.add(obj)
        }
        let ctor = op == "construct"
        let proxy = body.retType.flatMap({ t => proxies.get(t.ToString()) })
        let result: Type = if (ctor || proxy.isSome()) { PrimitiveType("UInt32") } else {
            body.retType.flatMap({ t => ASTCloner.Clone(t) as Type }) ?? PrimitiveType("Unit")
        }
        let signature = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), result, None, None)
        let helper = CreateFuncDecl("$js_" + owner.identifier.Val() + "_" + members.size.toString(), signature, None)
        CopyBasicInfo(f, helper)
        wasmSetPos(helper, f.begin)
        helper.fullPackageName = pkg.fullPackageName
        for (attr in [Attribute.GLOBAL, Attribute.FOREIGN, Attribute.C, Attribute.JS_IMPORT]) { helper.EnableAttr(attr) }
        signature.EnableAttr(Attribute.C)
        generated.add(helper)
        added.add(helper)
        members.add(JsProviderEntry(helper, op, name, ctor || proxy.isSome(), objects.toArray(), mapped))
        let call = CreateCallExpr(CreateRefExpr(helper.identifier.Val()), args)
        let value: Expr = if (ctor) { CreateAssignExpr(CreateRefExpr(tokenField), call) }
            else if (let Some(cls) <- proxy) {
                CreateCallExpr(CreateRefExpr(cls), ArrayList<FuncArg>([CreateFuncArg(call), CreateFuncArg(CreateUnitExpr())]))
            } else { call }
        let block = CreateBlock(ArrayList<Node>([value]))
        block.begin = f.end
        block.end = f.end
        body.body = block
        body.DisableAttr(Attribute.C)
        makeManaged(f)
    }
}

private func buildForeignSupportClass(clsName: String, ifaceName: Option<String>, disposeName: String,
    pos: Position): ClassDecl {
    let cls = ClassDecl()
    cls.identifier = SrcIdentifier(clsName)
    cls.EnableAttr(Attribute.GLOBAL)
    cls.EnableAttr(Attribute.COMPILER_ADD)
    if (let Some(iface) <- ifaceName) {
        cls.inheritedTypes.add(CreateRefType(iface))
    }
    let body = ClassBody()
    cls.body = body

    let field = VarDecl()
    field.identifier = SrcIdentifier(tokenField)
    field.isVar = true
    field.typeNode = PrimitiveType("UInt32")
    field.outerDecl = cls
    field.EnableAttr(Attribute.PRIVATE)
    field.EnableAttr(Attribute.IN_CLASSLIKE)
    field.EnableAttr(Attribute.COMPILER_ADD)
    body.decls.add(field)

    let propDecl = PropDecl()
    propDecl.identifier = SrcIdentifier(tokenProperty)
    propDecl.typeNode = PrimitiveType("UInt32")
    propDecl.outerDecl = cls
    propDecl.EnableAttr(Attribute.PUBLIC)
    propDecl.EnableAttr(Attribute.IN_CLASSLIKE)
    propDecl.EnableAttr(Attribute.COMPILER_ADD)
    InsertPropGetterSignature(propDecl, Attribute.COMPILER_ADD)
    let getter = propDecl.getters[0]
    getter.outerDecl = propDecl
    getter.funcBody.getOrThrow().body = CreateBlock(ArrayList<Node>([CreateRefExpr(tokenField)]))
    body.decls.add(propDecl)

    let ctorBody = CreateFuncBody(
        ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>([
            CreateFuncParam("raw", PrimitiveType("UInt32"), None, None),
            CreateFuncParam("_", PrimitiveType("Unit"), None, None)
        ]))]),
        None,
        CreateBlock(ArrayList<Node>([
            CreateAssignExpr(CreateMemberAccess(CreateRefExpr("this"), tokenField), CreateRefExpr("raw"))
        ])),
        None
    )
    ctorBody.parentClassLike = cls
    let ctor = CreateFuncDecl("init", ctorBody, None)
    ctor.outerDecl = cls
    ctor.EnableAttr(Attribute.PUBLIC)
    ctor.EnableAttr(Attribute.CONSTRUCTOR)
    ctor.EnableAttr(Attribute.IN_CLASSLIKE)
    body.decls.add(ctor)

    let disposeThen = CreateBlock(ArrayList<Node>([
        CreateAssignExpr(CreateRefExpr(tokenField), wasmIntLit("0u32")),
        wasmUnsafeBlock(ArrayList<Node>([wasmCallName("__cj_wasm_host_release", [CreateRefExpr("h")])]))
    ]))
    let disposeBody = CreateFuncBody(
        ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>())]),
        PrimitiveType("Unit"),
        CreateBlock(ArrayList<Node>([
            wasmLet("h", CreateRefExpr(tokenField)),
            CreateIfExpr(CreateBinaryExpr(CreateRefExpr("h"), wasmIntLit("0u32"), TokenKind.NOTEQ), disposeThen)
        ])),
        None
    )
    disposeBody.parentClassLike = cls
    let dispose = CreateFuncDecl(disposeName, disposeBody, None)
    dispose.outerDecl = cls
    dispose.EnableAttr(Attribute.PUBLIC)
    dispose.EnableAttr(Attribute.IN_CLASSLIKE)
    body.decls.add(dispose)

    let finalizerBody = CreateFuncBody(
        ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>())]),
        None,
        CreateBlock(ArrayList<Node>([
            CreateIfExpr(
                CreateBinaryExpr(CreateRefExpr(tokenField), wasmIntLit("0u32"), TokenKind.NOTEQ),
                CreateBlock(ArrayList<Node>([
                    wasmUnsafeBlock(ArrayList<Node>([wasmCallName("__cj_wasm_host_release", [CreateRefExpr(tokenField)])]))
                ]))
            )
        ])),
        None
    )
    finalizerBody.parentClassLike = cls
    let finalizer = CreateFuncDecl("~init", finalizerBody, None)
    finalizer.outerDecl = cls
    finalizer.EnableAttr(Attribute.FINALIZER)
    finalizer.EnableAttr(Attribute.IN_CLASSLIKE)
    body.decls.add(finalizer)

    wasmSetPos(cls, pos)
    return cls
}
