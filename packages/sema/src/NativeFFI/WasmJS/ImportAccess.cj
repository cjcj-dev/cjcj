package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{ASTMode, FuncDecl, Type, WasmJsAnnotationInfo}

// property, getter and setter turn a declaration into a member access on its host object.
func accessesProperty(info: WasmJsAnnotationInfo): Bool { return info.property || info.getter || info.setter }

// Returns whether a mapped function reads (true) or writes (false) its property; None is an ordinary call.
// A property function selects the access by arity; the result type is checked once types are resolved.
func functionAccess(info: WasmJsAnnotationInfo, f: FuncDecl): ?Bool {
    if (!accessesProperty(info)) { return None }
    let name = f.identifier.Val()
    let count = f.funcBody.getOrThrow().paramLists[0].params.size
    jsRequire(!info.isAsync, "property access cannot be async: " + name)
    jsRequire(!(info.getter && info.setter) && !(info.property && (info.getter || info.setter)),
        "property, getter and setter are mutually exclusive on function " + name)
    if (info.getter) { jsRequire(count == 0, "getter " + name + " must not take parameters") }
    if (info.setter) { jsRequire(count == 1, "setter " + name + " must take exactly one parameter") }
    jsRequire(count <= 1, "property function " + name + " must take no parameters to read or one to write")
    return count == 0
}

func checkAccessResult(read: Bool, result: String, name: String): Unit {
    if (read) {
        jsRequire(result != "Unit", "getter " + name + " must return a value")
    } else {
        jsRequire(result == "Unit", "setter " + name + " must return Unit")
    }
}

// Variables and properties already describe their access, so getter and setter must restate it exactly.
func checkVariableAccess(info: WasmJsAnnotationInfo, mutable: Bool, name: String): Unit {
    if (!accessesProperty(info)) { return }
    jsRequire(!info.isAsync, "property access cannot be async: " + name)
    if (info.property) {
        jsRequire(!info.getter && !info.setter, "property cannot be combined with getter or setter on " + name)
    } else {
        jsRequire(info.getter && info.setter == mutable, "getter and setter do not match the mutability of " + name)
    }
}

func isLocalType(t: ?Type): Bool {
    return t.flatMap({ node => node.modal }).map({ m => m.local != ASTMode.NOT }) ?? false
}

// Bridging clones only parameter types, so a generic or local signature must be rejected before it is dropped.
func checkBridgedSignature(f: FuncDecl): Unit {
    let body = f.funcBody.getOrThrow()
    jsRequire(f.GetGeneric().isNone() && !isLocalType(body.retType) &&
        !body.paramLists[0].params.toArray().any { p => isLocalType(p.typeNode) },
        "unsupported generic or local signature in " + f.identifier.Val())
}
