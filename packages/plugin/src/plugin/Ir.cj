package cjcj.plugin

import std.collection.*

// Plans carry only IDs and data. Handles never expose a compiler address.
public class IrPatchPlan {
    let diagnostics = ArrayList<String>()
    let edits = ArrayList<String>()
    func add(op: String, id: String, name: String, value: String, args: Array<IrExpr>,
        typeRef!: Option<TypeRef> = None): Unit {
        let fields = ArrayList<(String, String)>([("op", PluginQuote(op)), ("id", PluginQuote(id)),
            ("name", PluginQuote(name)), ("value", PluginQuote(value)), ("args", expressions(args))])
        if (let Some(tr) <- typeRef) { fields.add(("typeRef", encodeType(tr))) }
        edits.add(objectJson(fields.toArray()))
    }

    public func serialize(): String {
        objectJson([("patches", arrayJson(edits.toArray())), ("diagnostics", arrayJson(diagnostics.toArray()))])
    }
}

public class IrTypes {
    public let int32 = TypeRef("Int32")
    public let int64 = TypeRef("Int64")
    public let bool = TypeRef("Bool")
    public let unit = TypeRef("Unit")
    public let string = TypeRef("String")
    public func resolveType(qualifiedName: String): TypeRef { TypeRef(qualifiedName) }
}

public class IrContext <: PluginContext {
    public let types = IrTypes()
    init(req: PluginJson, plan: IrPatchPlan) { super(req, plan) }
    public func writeSymbolMeta(fn: IrFuncHandle, key: String, value: String): Unit {
        super.writeSymbolMeta(fn.symbol, key, value)
    }
}

public class IrModuleView {
    let funcs = ArrayList<IrFuncHandle>()
    let calls = ArrayList<IrCallHandle>()
    public func functions(): Array<IrFuncHandle> { funcs.toArray() }
    public func functionsWithAnnotation(name: String): Array<IrFuncHandle> {
        funcs.toArray().filter({ fn => fn.symbol.hasAnnotation(name) })
    }
    public func callsWhere(predicate: (IrCallHandle) -> Bool): Array<IrCallHandle> {
        calls.toArray().filter(predicate)
    }
}

public class IrParamHandle {
    IrParamHandle(let owner: String, public let name: String, public let paramType: TypeRef) {}
}

public class IrFuncHandle {
    let params = HashMap<String, IrParamHandle>()
    IrFuncHandle(let plan: IrPatchPlan, public let symbol: SymbolRef, public let stableKey: Int32) {}
    public prop userParamCount: Int64 { get() { symbol.userParamCount } }

    public func appendHiddenParam(name: String, paramType: TypeRef): IrParamHandle {
        if (params.contains(name)) { throw IllegalArgumentException("duplicate hidden parameter " + name) }
        let handle = IrParamHandle(symbol.id, name, paramType)
        params[name] = handle
        plan.add("param", symbol.id, name, paramType.name, [], typeRef: Some(paramType))
        handle
    }
    public func hiddenParam(name: String): IrParamHandle { params[name] }
    public func wrapBody(before!: Option<IrExpr> = None, after!: Option<IrExpr> = None): Unit {
        if (let Some(expr) <- before) { insertBefore(expr) }
        if (let Some(expr) <- after) { insertAfter(expr) }
    }
    public func insertBefore(expr: IrExpr): Unit { plan.add("before", symbol.id, "", "", [expr]) }
    public func insertAfter(expr: IrExpr): Unit { plan.add("after", symbol.id, "", "", [expr]) }
}

public class IrCallHandle {
    IrCallHandle(let id: String, public let enclosingFunc: IrFuncHandle, public let callee: SymbolRef) {}
    public prop caller: SymbolRef { get() { enclosingFunc.symbol } }
    public func appendArgs(args: Array<IrExpr>): Unit { enclosingFunc.plan.add("append", id, "", "", args) }
    public func rewriteCallArgs(args: Array<IrExpr>): Unit { enclosingFunc.plan.add("rewrite", id, "", "", args) }
    public func replaceCall(calleeQualifiedName: String, args: Array<IrExpr>): Unit {
        enclosingFunc.plan.add("replace", id, calleeQualifiedName, "", args)
    }
}

public class IrExpr {
    IrExpr(let op: String, let value: String, let args: Array<IrExpr>, let owner!: String = "") {}
}

public func IrCall(receiver: IrExpr, methodName: String, args: Array<IrExpr>): IrExpr {
    IrExpr("method", methodName, [receiver].concat(args))
}
public func IrStaticCall(qualifiedName: String, args: Array<IrExpr>): IrExpr { IrExpr("static", qualifiedName, args) }
public func IrParam(handle: IrParamHandle): IrExpr { IrExpr("param", handle.name, [], owner: handle.owner) }
public func IrConstInt32(value: Int32): IrExpr { IrExpr("i32", value.toString(), []) }
public func IrConstInt64(value: Int64): IrExpr { IrExpr("i64", value.toString(), []) }
public func IrConstBool(value: Bool): IrExpr { IrExpr("bool", value.toString(), []) }
public func IrConstString(value: String): IrExpr { IrExpr("string", value, []) }
