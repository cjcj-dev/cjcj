package cjcj::ast

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::lex.*

// Exact pre/post visit trace of the walker on a fixture with multi-element child lists at
// several levels (file decls, param lists, params, block body, call args, tuple children).
// Any change to child visit order, pre/post interleaving or child coverage changes the trace.
private func walkerOrderFixture(): File {
    let file = walkerFixtureForOrder()
    file.decls.add(CreateVarDecl("g", CreateLitConstExpr(LitConstKind.INTEGER, "7"), CreateRefType("Int")))
    return file
}

private func walkerFixtureForOrder(): File {
    let file = File()
    let params = ArrayList<FuncParam>()
    params.add(CreateFuncParam("argc", PrimitiveType("Int32"), None, None))
    let argvArgs = ArrayList<Type>()
    argvArgs.add(CreateRefType("String"))
    params.add(CreateFuncParam("argv", CreateRefType("Array", argvArgs), None, None))
    let bodyNodes = ArrayList<Node>()
    bodyNodes.add(CreateVarDecl("a", CreateLitConstExpr(LitConstKind.INTEGER, "40"), CreateRefType("Int")))
    let unaryA = UnaryExpr()
    unaryA.op = TokenKind.SUB
    unaryA.expr = CreateRefExpr("a")
    bodyNodes.add(CreateVarDecl("b", CreateBinaryExpr(CreateLitConstExpr(LitConstKind.INTEGER, "2"), unaryA, TokenKind.EXP), None))
    let printArgs = ArrayList<FuncArg>()
    let tupleLit = TupleLit()
    tupleLit.children.add(CreateBinaryExpr(CreateRefExpr("a"), CreateRefExpr("b"), TokenKind.ADD))
    tupleLit.children.add(CreateRefExpr("c"))
    printArgs.add(CreateFuncArg(tupleLit))
    printArgs.add(CreateFuncArg(CreateRefExpr("d")))
    bodyNodes.add(CreateCallExpr(CreateRefExpr("print"), printArgs))
    let paramLists = ArrayList<FuncParamList>()
    paramLists.add(CreateFuncParamList(params))
    let funcBody = CreateFuncBody(paramLists, None, CreateBlock(bodyNodes), None)
    file.decls.add(CreateFuncDecl("main", funcBody, None))
    return file
}

private func walkerOrderLabel(node: Node): String {
    let k = node.astKind
    var label = "?"
    if (k == ASTKind.FILE) { label = "File" }
    else if (k == ASTKind.FUNC_DECL) { label = "FuncDecl" }
    else if (k == ASTKind.FUNC_BODY) { label = "FuncBody" }
    else if (k == ASTKind.FUNC_PARAM_LIST) { label = "ParamList" }
    else if (k == ASTKind.FUNC_PARAM) { label = "Param" }
    else if (k == ASTKind.PRIMITIVE_TYPE) { label = "PrimTy" }
    else if (k == ASTKind.REF_TYPE) { label = "RefTy" }
    else if (k == ASTKind.BLOCK) { label = "Block" }
    else if (k == ASTKind.VAR_DECL) { label = "VarDecl" }
    else if (k == ASTKind.LIT_CONST_EXPR) { label = "Lit" }
    else if (k == ASTKind.UNARY_EXPR) { label = "Unary" }
    else if (k == ASTKind.BINARY_EXPR) { label = "Binary" }
    else if (k == ASTKind.REF_EXPR) { label = "Ref" }
    else if (k == ASTKind.CALL_EXPR) { label = "Call" }
    else if (k == ASTKind.FUNC_ARG) { label = "Arg" }
    else if (k == ASTKind.TUPLE_LIT) { label = "Tuple" }
    if (let Some(decl) <- (node as Decl)) {
        label = label + ":" + decl.identifier.Val()
    }
    return label
}

private func walkerOrderTrace(file: File): String {
    let trace = StringBuilder()
    Walker(file, localVisits: true, visitPre: { node: Node =>
        trace.append("<")
        trace.append(walkerOrderLabel(node))
        trace.append(" ")
        VisitAction.WALK_CHILDREN
    }, visitPost: { node: Node =>
        trace.append(">")
        trace.append(walkerOrderLabel(node))
        trace.append(" ")
        VisitAction.WALK_CHILDREN
    }).Walk()
    return trace.toString()
}

let WALKER_ORDER_GOLDEN = "<File <FuncDecl:main <FuncBody <ParamList <Param:argc <PrimTy >PrimTy >Param:argc <Param:argv <RefTy <RefTy >RefTy >RefTy >Param:argv >ParamList <Block <VarDecl:a <RefTy >RefTy <Lit >Lit >VarDecl:a <VarDecl:b <Binary <Lit >Lit <Unary <Ref >Ref >Unary >Binary >VarDecl:b <Call <Ref >Ref <Arg <Tuple <Binary <Ref >Ref <Ref >Ref >Binary <Ref >Ref >Tuple >Arg <Arg <Ref >Ref >Arg >Call >Block >FuncBody >FuncDecl:main <VarDecl:g <RefTy >RefTy <Lit >Lit >VarDecl:g >File "

@Test
class WalkerOrderTest {
    @TestCase
    func preAndPostOrderTraceIsExact(): Unit {
        let actual = walkerOrderTrace(walkerOrderFixture())
        if (actual != WALKER_ORDER_GOLDEN) {
            println("WALKER_ORDER_ACTUAL=[${actual}]")
        }
        @Expect(actual, WALKER_ORDER_GOLDEN)
    }
}
