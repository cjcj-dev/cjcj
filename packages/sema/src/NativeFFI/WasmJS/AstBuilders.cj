package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.Position
import std.collection.*

private let wasmPrimitiveNames = ["Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64",
    "Bool", "Float16", "Float32", "Float64", "Rune", "Unit", "Nothing"]

func wasmSetPos(node: Node, pos: Position): Unit {
    Walker(node, visitPre: { n =>
        if (n.begin.IsZero()) { n.begin = pos }
        if (n.end.IsZero()) { n.end = pos }
        if (let Some(d) <- (n as Decl) && d.identifier.ZeroPos()) { d.identifier.SetPos(pos, pos) }
        VisitAction.WALK_CHILDREN
    }).Walk()
}

func wasmUnsafeBlock(nodes: ArrayList<Node>): Block {
    let block = CreateBlock(nodes)
    block.EnableAttr(Attribute.UNSAFE)
    Walker(block, visitPre: { cur =>
        if (cur is CallExpr || cur is OverloadableExpr) { cur.EnableAttr(Attribute.UNSAFE) }
        VisitAction.WALK_CHILDREN
    }).Walk()
    return block
}

func wasmIntLit(value: String): LitConstExpr {
    let lit = CreateLitConstExpr(LitConstKind.INTEGER, value)
    lit.EnableAttr(Attribute.COMPILER_ADD)
    return lit
}

func wasmCall(callee: Expr, args: Array<Expr>): CallExpr {
    let list = ArrayList<FuncArg>()
    for (arg in args) { list.add(CreateFuncArg(arg)) }
    return CreateCallExpr(callee, list)
}

func wasmCallName(name: String, args: Array<Expr>): CallExpr {
    return wasmCall(CreateRefExpr(name), args)
}

func wasmMethodCall(base: Expr, method: String, args: Array<Expr>): CallExpr {
    return wasmCall(CreateMemberAccess(base, method), args)
}

func wasmGenericRef(name: String, typeArgs: Array<Type>): RefExpr {
    let ref = CreateRefExpr(name)
    for (t in typeArgs) { ref.typeArguments.add(t) }
    return ref
}

func wasmGenericMember(base: Expr, field: String, typeArgs: Array<Type>): MemberAccess {
    let access = CreateMemberAccess(base, field)
    for (t in typeArgs) { access.typeArguments.add(t) }
    return access
}

func wasmPointerCast(elemType: Type, addr: Expr): CallExpr {
    return wasmCall(wasmGenericRef("CPointer", [elemType]), [addr])
}

func wasmTypeConv(primName: String, expr: Expr): TypeConvExpr {
    let conv = TypeConvExpr()
    conv.typeNode = PrimitiveType(primName)
    conv.expr = expr
    conv.EnableAttr(Attribute.COMPILER_ADD)
    return conv
}

func wasmLet(name: String, initExpr: Expr, isVar!: Bool = false): VarDecl {
    let decl = CreateVarDecl(name, initExpr, None)
    decl.isVar = isVar
    return decl
}

func wasmWhile(cond: Expr, bodyNodes: ArrayList<Node>): WhileExpr {
    let loop = WhileExpr()
    loop.condExpr = cond
    loop.body = CreateBlock(bodyNodes)
    loop.EnableAttr(Attribute.COMPILER_ADD)
    return loop
}

func wasmIncr(expr: Expr): IncOrDecExpr {
    let inc = IncOrDecExpr()
    inc.expr = expr
    inc.op = TokenKind.INCR
    inc.EnableAttr(Attribute.COMPILER_ADD)
    return inc
}

func wasmTypeFromString(t: String): Type {
    if (t.startsWith("Option<") && t.endsWith(">")) {
        return CreateRefType("Option", ArrayList<Type>([wasmTypeFromString(jsInner(t))]))
    }
    if (t.startsWith("Array<") && t.endsWith(">")) {
        return CreateRefType("Array", ArrayList<Type>([wasmTypeFromString(jsInner(t))]))
    }
    if (t.startsWith("CPointer<") && t.endsWith(">")) {
        return CreateRefType("CPointer", ArrayList<Type>([wasmTypeFromString(jsInner(t))]))
    }
    if (wasmPrimitiveNames.contains(t)) {
        return PrimitiveType(t)
    }
    return CreateRefType(t)
}

func wasmForeignFunc(name: String, params: ArrayList<FuncParam>, ret: Type, pos: Position): FuncDecl {
    let fb = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), ret, None, None)
    let fd = CreateFuncDecl(name, fb, None)
    fd.EnableAttr(Attribute.GLOBAL)
    fd.EnableAttr(Attribute.FOREIGN)
    wasmSetPos(fd, pos)
    return fd
}

func wasmFunc(name: String, params: ArrayList<FuncParam>, ret: Type, bodyNodes: ArrayList<Node>, pos: Position,
    isPrivate!: Bool = false): FuncDecl {
    let fb = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), ret, CreateBlock(bodyNodes), None)
    let fd = CreateFuncDecl(name, fb, None)
    fd.EnableAttr(Attribute.GLOBAL)
    if (isPrivate) { fd.EnableAttr(Attribute.PRIVATE) }
    wasmSetPos(fd, pos)
    return fd
}
