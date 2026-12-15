package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import std.collection.*

// Keep the Future itself rooted until the adapter observes completion or disposes.
// tryGet and get preserve the ordinary Cangjie failure and result semantics.
class JsFutureResults {
    let observers = HashMap<Decl,(FuncDecl,FuncDecl)>()

    func prepare(pkg: Package, bridges: HashSet<Int64>): Unit {
        for (file in pkg.files) {
            let added = ArrayList<FuncDecl>()
            for (d in file.decls where d is FuncDecl && (d.TestAttr(Attribute.JS_EXPORT) ||
                bridges.contains(d.objectId))) {
                let f = (d as FuncDecl).getOrThrow()
                let future = f.funcBody.flatMap({ b => b.retType }).flatMap({ t => t as RefType }) ?? continue
                if (!future.ToString().startsWith("Future<") || future.typeArguments.size != 1) { continue }
                let params = { => ArrayList<FuncParam>([CreateFuncParam("task",
                    (ASTCloner.Clone(future) as Type).getOrThrow(), None, None)]) }
                let call = { receiver: Expr, name: String => CreateCallExpr(CreateMemberAccess(receiver, name), ArrayList<FuncArg>()) }
                let stem = "$js_future_" + observers.size.toString()
                let ready = bridgeFunction(stem + "_ready", f, params(), PrimitiveType("Bool"),
                    call(call(CreateRefExpr("task"), "tryGet"), "isSome"))
                let get = bridgeFunction(stem + "_get", f, params(),
                    (ASTCloner.Clone(future.typeArguments[0]) as Type).getOrThrow(), call(CreateRefExpr("task"), "get"))
                observers.add(f, (ready, get))
                bridges.add(ready.objectId)
                bridges.add(get.objectId)
                added.add(ready)
                added.add(get)
            }
            for (f in added) { attachJsDecl(f, file, pkg.fullPackageName); file.decls.add(f) }
        }
    }
}
