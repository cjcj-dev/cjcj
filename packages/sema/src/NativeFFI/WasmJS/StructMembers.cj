package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.Position
import std.collection.*

func structBox(name: String): String { return "__cj_wasm_value_" + name }

// Plain records use W6's structural constructor. A struct with observable
// behaviour needs a persistent box so mutations survive successive JS calls.
func needsStructReceiver(d: Decl): Bool {
    if (!(d is StructDecl)) { return false }
    let fields = ArrayList<String>()
    let ctors = ArrayList<FuncBody>()
    for (m in d.GetMemberDecls() where !m.TestAnyAttr(Attribute.PRIVATE, Attribute.PROTECTED, Attribute.JS_EXPORT_IGNORE)) {
        if (m.TestAttr(Attribute.COMPILER_ADD)) { continue }
        if (m is PropDecl) { return true }
        if (let Some(f) <- (m as FuncDecl)) {
            if (!f.TestAttr(Attribute.CONSTRUCTOR)) { return true }
            if (let Some(body) <- f.funcBody) { ctors.add(body) }
        } else if (let Some(primary) <- (m as PrimaryCtorDecl)) {
            if (let Some(body) <- primary.funcBody) {
                ctors.add(body)
                for (p in body.paramLists[0].params where p.isMemberParam) { fields.add(p.identifier.Val()) }
            }
        } else if (let Some(v) <- (m as VarDecl)) { fields.add(v.identifier.Val()) }
    }
    if (ctors.size != 1) { return true }
    let params = ctors[0].paramLists[0].params
    if (params.size != fields.size) { return true }
    for (i in 0..params.size where params[i].identifier.Val() != fields[i]) { return true }
    return false
}

private func argumentCall(name: String, value: Expr): CallExpr {
    return CreateCallExpr(CreateRefExpr(name), ArrayList<FuncArg>([CreateFuncArg(value)]))
}

// A structural JS value has no persistent identity. A temporary W4 root owns
// the boxed Cangjie value while fields are being copied across the boundary.
class JsStructBridges {
    let entries = HashMap<Decl, ArrayList<JsClassEntry>>()
    let adapters = HashMap<Decl, FuncDecl>()
    private let types = HashSet<String>()

    func prepare(pkg: Package, bridges: HashSet<Int64>): Unit {
        let proxies = HashMap<String,String>()
        for (file in pkg.files) {
            for (d in file.decls where d is ClassLikeDecl && d.TestAttr(Attribute.JS_IMPORT)) {
                let name = d.identifier.Val()
                proxies.add(name, if (d is InterfaceDecl) { "__cj_wasm_proxy_" + name } else { name })
            }
            for (d in file.decls where d is StructDecl && d.TestAttr(Attribute.JS_EXPORT)) {
                types.add(d.identifier.Val())
            }
        }
        if (types.isEmpty() && proxies.isEmpty()) { return }
        for (file in pkg.files) {
            let added = ArrayList<Decl>()
            for (d in file.decls where d is StructDecl && d.TestAttr(Attribute.JS_EXPORT) && d.GetGeneric().isNone()) {
                let name = d.identifier.Val()
                let box = structBox(name)
                let members = ArrayList<JsClassEntry>()
                entries.add(d, members)
                added.add(buildStructBoxClass(box, name, d.begin))
                if (needsStructReceiver(d)) { continue }
                let fields = ArrayList<VarDecl>()
                for (m in d.GetMemberDecls() where !m.TestAnyAttr(Attribute.PRIVATE, Attribute.PROTECTED,
                    Attribute.STATIC) && !m.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.JS_EXPORT_IGNORE)) {
                    if (let Some(v) <- (m as VarDecl)) { fields.add(v) }
                    if (let Some(c) <- (m as PrimaryCtorDecl)) {
                        for (p in c.funcBody.getOrThrow().paramLists[0].params where p.isMemberParam &&
                            !p.TestAnyAttr(Attribute.PRIVATE, Attribute.PROTECTED, Attribute.JS_EXPORT_IGNORE)) { fields.add(p) }
                    }
                }
                func build(kind: String, member: Decl, params: ArrayList<FuncParam>, ret: Type, value: Expr): Unit {
                    let f = bridgeFunction("$js_struct_" + name + "_" + members.size.toString(), member, params, ret, value)
                    members.add(JsClassEntry(kind, member, f))
                    bridges.add(f.objectId)
                    added.add(f)
                }
                let params = ArrayList<FuncParam>()
                let args = ArrayList<FuncArg>()
                for (field in fields) {
                    let nm = field.identifier.Val()
                    let t = field.typeNode ?? continue
                    params.add(CreateFuncParam(nm, cloneStructType(t), None, None))
                    let named = (field as FuncParam).map({ p => p.isNamedParam }) ?? false
                    args.add(CreateFuncArg(CreateRefExpr(nm), if (named) { nm } else { "" }))
                    build("field", field, ArrayList<FuncParam>([CreateFuncParam("box", CreateRefType(box), None, None)]),
                        cloneStructType(t), CreateMemberAccess(CreateMemberAccess(CreateRefExpr("box"), "value"), nm))
                }
                build("construct", d, params, CreateRefType(box),
                    argumentCall(box, CreateCallExpr(CreateRefExpr(name), args)))
            }
            for (d in added) { attachJsDecl(d, file, pkg.fullPackageName); file.decls.add(d) }
            added.clear()
            for (d in file.decls where d is FuncDecl &&
                (d.TestAttr(Attribute.JS_EXPORT) || bridges.contains(d.objectId))) {
                let f = (d as FuncDecl).getOrThrow()
                let body = f.funcBody.getOrThrow()
                let ret = body.retType ?? continue
                let params = ArrayList<FuncParam>()
                let args = ArrayList<FuncArg>()
                let hostResult = proxies.contains(ret.ToString())
                var wrapped = types.contains(ret.ToString()) || hostResult
                for (p in body.paramLists[0].params) {
                    let t = p.typeNode.getOrThrow()
                    let st = types.contains(t.ToString())
                    let proxy = proxies.get(t.ToString())
                    wrapped = wrapped || st || proxy.isSome()
                    params.add(CreateFuncParam(p.identifier.Val(), if (st) { CreateRefType(structBox(t.ToString())) }
                        else if (proxy.isSome()) { PrimitiveType("UInt32") } else { cloneStructType(t) }, None, None))
                    let v = CreateRefExpr(p.identifier.Val())
                    args.add(CreateFuncArg(if (st) { CreateMemberAccess(v, "value") } else if (let Some(cls) <- proxy) {
                        CreateCallExpr(CreateRefExpr(cls), ArrayList<FuncArg>([
                            CreateFuncArg(argumentCall("__cj_wasm_keep", v)), CreateFuncArg(CreateUnitExpr())]))
                    } else { v }))
                }
                if (!wrapped) { continue }
                let result = types.contains(ret.ToString())
                let call = CreateCallExpr(CreateRefExpr(f.identifier.Val()), args)
                let adapter = bridgeFunction("$js_value_entry_" + adapters.size.toString(), f, params,
                    if (result) { CreateRefType(structBox(ret.ToString())) } else if (hostResult) { PrimitiveType("UInt32") } else { cloneStructType(ret) },
                    if (result) { argumentCall(structBox(ret.ToString()), call) }
                    else if (hostResult) { argumentCall("__cj_wasm_keep", CreateMemberAccess(call, tokenProperty)) } else { call })
                adapters.add(f, adapter)
                bridges.add(adapter.objectId)
                added.add(adapter)
            }
            for (d in added) { attachJsDecl(d, file, pkg.fullPackageName); file.decls.add(d) }
        }
    }
}

private func buildStructBoxClass(box: String, targetName: String, pos: Position): ClassDecl {
    let cls = ClassDecl()
    cls.identifier = SrcIdentifier(box)
    cls.EnableAttr(Attribute.GLOBAL)
    cls.EnableAttr(Attribute.COMPILER_ADD)
    let body = ClassBody()
    cls.body = body

    let field = VarDecl()
    field.identifier = SrcIdentifier("value")
    field.isVar = true
    field.typeNode = CreateRefType(targetName)
    field.outerDecl = cls
    field.EnableAttr(Attribute.PUBLIC)
    field.EnableAttr(Attribute.IN_CLASSLIKE)
    field.EnableAttr(Attribute.COMPILER_ADD)
    body.decls.add(field)

    let ctorBody = CreateFuncBody(
        ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>([
            CreateFuncParam("v", CreateRefType(targetName), None, None)
        ]))]),
        None,
        CreateBlock(ArrayList<Node>([CreateAssignExpr(CreateRefExpr("value"), CreateRefExpr("v"))])),
        None
    )
    ctorBody.parentClassLike = cls
    let ctor = CreateFuncDecl("init", ctorBody, None)
    ctor.outerDecl = cls
    ctor.EnableAttr(Attribute.PUBLIC)
    ctor.EnableAttr(Attribute.CONSTRUCTOR)
    ctor.EnableAttr(Attribute.IN_CLASSLIKE)
    body.decls.add(ctor)

    wasmSetPos(cls, pos)
    return cls
}

private func cloneStructType(t: Type): Type { return (ASTCloner.Clone(t) as Type).getOrThrow() }

func bridgeFunction(name: String, origin: Decl, params: ArrayList<FuncParam>, ret: Type, expr: Expr): FuncDecl {
    let body = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), ret,
        CreateBlock(ArrayList<Node>([expr])), None)
    let f = CreateFuncDecl(name, body, None)
    CopyBasicInfo(origin, f)
    f.fullPackageName = origin.fullPackageName
    f.EnableAttr(Attribute.GLOBAL)
    f.EnableAttr(Attribute.PRIVATE)
    return f
}
