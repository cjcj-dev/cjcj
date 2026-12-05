package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::parse.Parser
import std.collection.*

struct JsProviderEntry {
    JsProviderEntry(let function: FuncDecl, let operation: String, let name: String,
        let objectResult: Bool, let objectParams: Array<Bool>) {}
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

    func isGenerated(d: Decl): Bool { return generated.contains(d) }

    func prepare(pkg: Package, diag: DiagnosticEngine, sources: SourceManager): Unit {
        let proxies = HashMap<String, String>()
        for (file in pkg.files) {
            for (d in file.decls where d.TestAttr(Attribute.JS_IMPORT) && d is ClassLikeDecl) {
                let name = d.identifier.Val()
                proxies.add(name, if (d is InterfaceDecl) { "__cj_wasm_proxy_" + name } else { name })
            }
        }
        if (proxies.isEmpty()) { return }
        let hooks = pkg.files[0]
        let hookSource = "foreign func __cj_wasm_host_retain(h: UInt32): UInt32\n" +
            "foreign func __cj_wasm_host_release(h: UInt32): Unit\n" +
            "func __cj_wasm_keep(h: UInt32): UInt32 { unsafe { __cj_wasm_host_retain(h) } }"
        let parsedHooks = Parser(hookSource, diag, sources, pos: hooks.begin).ParseTopLevel()
        for (decl in parsedHooks.decls) {
            let f = (decl as FuncDecl).getOrThrow()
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
                    let support = "class " + cls + (if (iface) { " <: " + name } else { "" }) + " {\n" +
                        "private var " + tokenField + ": UInt32\npublic prop " + tokenProperty + ": UInt32 { get() { " +
                        tokenField + " } }\npublic init(raw: UInt32, _: Unit) { this." + tokenField + " = raw }\n" +
                        "public func " + disposeName + "(): Unit { let h = " + tokenField +
                        "\nif (h != 0u32) { " + tokenField + " = 0u32; unsafe { __cj_wasm_host_release(h) } } }\n" +
                        "~init() { if (" + tokenField + " != 0u32) { unsafe { __cj_wasm_host_release(" + tokenField + ") } } }\n}"
                    let parsed = Parser(support, diag, sources, pos: owner.begin).SetCurFile(file).ParseTopLevel()
                    if (parsed.decls.isEmpty()) { continue }
                    let holder = (parsed.decls[0] as ClassDecl).getOrThrow()
                    let target = if (iface) { holder } else { (owner as ClassDecl).getOrThrow() }
                    let originals = owner.GetMemberDecls().toArray()
                    if (iface) {
                        added.add(holder)
                        for (source in holder.GetMemberDecls() where source.identifier.Val() == disposeName) {
                            let dispose = (ASTCloner.Clone(source) as FuncDecl).getOrThrow()
                            dispose.funcBody.getOrThrow().body = None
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
                        InsertPropGetterSignature(signature, Attribute.COMPILER_ADD)
                        owner.GetMemberDecls().add(signature)
                    } else {
                        for (m in holder.GetMemberDecls()) {
                            m.outerDecl = target
                            target.GetMemberDecls().add(m)
                        }
                    }
                    for (original in originals) {
                        let m = if (iface) { (ASTCloner.Clone(original) as Decl).getOrThrow() } else { original }
                        m.outerDecl = target
                        makeManaged(m)
                        if (iface) { m.EnableAttr(Attribute.PUBLIC); target.GetMemberDecls().add(m) }
                        if (let Some(f) <- (m as FuncDecl)) {
                            let ctor = f.TestAttr(Attribute.CONSTRUCTOR)
                            let stat = f.TestAttr(Attribute.STATIC)
                            let op = if (ctor) { "construct" } else if (stat) {
                                "static-method:" + (annotation(owner).name ?? name)
                            } else { "method" }
                            install(pkg, d, f, op, if (ctor) { annotation(owner).name ?? name } else { m.identifier.Val() },
                                proxies, members, added)
                        } else if (let Some(propertyDecl) <- (m as PropDecl)) {
                            InsertPropGetterSignature(propertyDecl, Attribute.COMPILER_ADD)
                            let get = propertyDecl.getters[0]
                            get.funcBody.getOrThrow().retType = ASTCloner.Clone(propertyDecl.typeNode.getOrThrow()) as Type
                            install(pkg, d, get, "get-property", propertyDecl.identifier.Val(), proxies, members, added)
                            if (propertyDecl.isVar) {
                                InsertPropSetterSignature(propertyDecl, Attribute.COMPILER_ADD)
                                let set = propertyDecl.setters[0]
                                let value = set.funcBody.getOrThrow().paramLists[0].params[0]
                                value.typeNode = ASTCloner.Clone(propertyDecl.typeNode.getOrThrow()) as Type
                                value.identifier = SrcIdentifier("value")
                                install(pkg, d, set, "set-property", propertyDecl.identifier.Val(), proxies, members, added)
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
                    install(pkg, d, f, "call", annotation(d).name ?? d.identifier.Val(), proxies, members, added)
                    entries.add(d, members)
                }
            }
            for (decl in added) { file.decls.add(decl); attachJsDecl(decl, file, pkg.fullPackageName) }
        }
    }

    private func install(pkg: Package, owner: Decl, f: FuncDecl, op: String, name: String,
        proxies: HashMap<String,String>, members: ArrayList<JsProviderEntry>, added: ArrayList<Decl>): Unit {
        let body = f.funcBody.getOrThrow()
        let params = ArrayList<FuncParam>()
        let args = ArrayList<FuncArg>()
        let objects = ArrayList<Bool>()
        if (["method","get-property","set-property"].contains(op)) {
            params.add(CreateFuncParam("receiver", PrimitiveType("UInt32"), None, None))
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
        helper.fullPackageName = pkg.fullPackageName
        for (attr in [Attribute.GLOBAL, Attribute.FOREIGN, Attribute.C, Attribute.JS_IMPORT]) { helper.EnableAttr(attr) }
        signature.EnableAttr(Attribute.C)
        generated.add(helper)
        added.add(helper)
        members.add(JsProviderEntry(helper, op, name, ctor || proxy.isSome(), objects.toArray()))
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
