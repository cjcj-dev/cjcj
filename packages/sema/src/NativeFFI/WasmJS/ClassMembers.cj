package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import std.collection.*

struct JsClassEntry {
    JsClassEntry(let kind: String, let member: Decl, let function: FuncDecl) {}
}

// Let ordinary overload resolution, dispatch and property desugaring build the
// managed side of each entry. LLVM only converts its boundary parameters.
class JsClassBridges {
    let entries = HashMap<Decl, ArrayList<JsClassEntry>>()

    func prepare(pkg: Package, bridges: HashSet<Int64>): Unit {
        for (file in pkg.files) {
            let generated = ArrayList<Decl>()
            for (d in file.decls where d.TestAttr(Attribute.JS_EXPORT)) {
                let owner = d
                let boxed = needsStructReceiver(d)
                if (!(owner is ClassDecl) && !boxed) { continue }
                if (owner.GetGeneric().isSome()) { continue }
                let members = ArrayList<JsClassEntry>()
                entries.add(owner, members)
                func bridge(kind: String, member: Decl, parameters: ArrayList<FuncParam>, result: ?Type,
                    value: Expr): Unit {
                    let body = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(parameters)]),
                        result, CreateBlock(ArrayList<Node>([value])), None)
                    let name = "$wasmjs_" + owner.identifier.Val() + "_" + members.size.toString()
                    let f = CreateFuncDecl(name, body, None)
                    CopyBasicInfo(member, f)
                    f.fullPackageName = pkg.fullPackageName
                    f.EnableAttr(Attribute.GLOBAL)
                    f.EnableAttr(Attribute.PRIVATE)
                    AddCurFile(f, file: file)
                    members.add(JsClassEntry(kind, member, f))
                    bridges.add(f.objectId)
                    generated.add(f)
                }
                let own = owner.identifier.Val()
                let storage = if (boxed) { structBox(own) } else { own }
                func self(): Expr {
                    let ref = CreateRefExpr("$self")
                    return if (boxed) { CreateMemberAccess(ref, "value") } else { ref }
                }
                func receiver(): ArrayList<FuncParam> {
                    return ArrayList<FuncParam>([CreateFuncParam("$self", CreateRefType(storage), None, None)])
                }
                bridge("identity", owner, receiver(), CreateRefType(storage), CreateRefExpr("$self"))
                func property(member: VarDecl) {
                    let t = member.typeNode ?? return
                    let name = member.identifier.Val()
                    bridge("get", member, receiver(), cloneType(t), CreateMemberAccess(self(), name))
                    if (member.isVar) {
                        let params = receiver()
                        params.add(CreateFuncParam("value", cloneType(t), None, None))
                        bridge("set", member, params, PrimitiveType("Unit"),
                            CreateAssignExpr(CreateMemberAccess(self(), name), CreateRefExpr("value")))
                    }
                }
                let hasCtor = owner.GetMemberDecls().toArray().any { m =>
                    m.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR) || m is PrimaryCtorDecl
                }
                if (!hasCtor && !owner.TestAttr(Attribute.ABSTRACT)) {
                    bridge("ctor", owner, ArrayList<FuncParam>(), CreateRefType(own),
                        CreateCallExpr(CreateRefExpr(own), ArrayList<FuncArg>()))
                }
                for (member in owner.GetMemberDecls() where
                    !member.TestAnyAttr(Attribute.PRIVATE, Attribute.PROTECTED, Attribute.JS_EXPORT_IGNORE) &&
                    (!member.TestAttr(Attribute.COMPILER_ADD) || member.TestAttr(Attribute.PRIMARY_CONSTRUCTOR))) {
                    let name = member.identifier.Val()
                    let bodyOpt = if (let Some(f) <- (member as FuncDecl)) {
                        if (f.IsFinalizer() || f.GetGeneric().isSome()) { continue }
                        f.funcBody
                    } else { (member as PrimaryCtorDecl).flatMap({ f => f.funcBody }) }
                    if (let Some(body) <- bodyOpt) {
                        let ctor = member.TestAttr(Attribute.CONSTRUCTOR) || member is PrimaryCtorDecl
                        if (ctor && owner.TestAttr(Attribute.ABSTRACT)) { continue }
                        let stat = member.TestAttr(Attribute.STATIC)
                        let params = if (ctor || stat) { ArrayList<FuncParam>() } else { receiver() }
                        let args = ArrayList<FuncArg>()
                        for (p in body.paramLists[0].params) {
                            if (p.isMemberParam && !p.TestAnyAttr(Attribute.PRIVATE, Attribute.PROTECTED, Attribute.JS_EXPORT_IGNORE)) {
                                property(p)
                            }
                            let label = p.identifier.Val()
                            params.add(CreateFuncParam(label, cloneType(p.typeNode.getOrThrow()), None, None))
                            args.add(CreateFuncArg(CreateRefExpr(label), if (p.isNamedParam) { label } else { "" }))
                        }
                        let callee: Expr = if (ctor) { CreateRefExpr(own) } else {
                            CreateMemberAccess(if (stat) { CreateRefExpr(own) } else { self() }, name)
                        }
                        let result: ?Type = if (ctor) { Some(CreateRefType(own)) } else { body.retType.map(cloneType) }
                        bridge(if (ctor) { "ctor" } else if (stat) { "static-method" } else { "method" },
                            member, params, result, CreateCallExpr(callee, args))
                    } else if (let Some(field) <- (member as VarDecl)) {
                        if (!field.TestAttr(Attribute.STATIC)) { property(field) }
                    }
                }
            }
            file.decls.add(all: generated)
        }
    }
}

private func cloneType(t: Type): Type { return (ASTCloner.Clone(t) as Type).getOrThrow() }

// ParseTopLevel gives synthesized declarations a temporary File. Resolve all
// references through the original file's imports and package visibility.
func attachJsDecl(d: Decl, file: File, pkg: String): Unit {
    Walker(d, visitPre: { node =>
        node.curFile = file
        if (let Some(member) <- (node as Decl)) { member.fullPackageName = pkg }
        VisitAction.WALK_CHILDREN
    }).Walk()
}
