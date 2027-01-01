package cjcj::sema.Test

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.Desugar.AfterTypeCheck.LookupEnumMember

private let OPTION_VALUE_CTOR = "Some"
let OPTION_NONE_CTOR = "None"

// Mock generation runs after type checking. Missing types here indicate an
// incomplete AST, unlike an optional declaration found during lookup.
func MockTypeOf(node: Node): Ty {
    node.GetTy() ?? throw IllegalStateException("missing type during mock generation")
}

func MockSignatureOf(node: Node): FuncTy {
    (MockTypeOf(node) as FuncTy) ?? throw IllegalStateException("expected a function type during mock generation")
}

func CloneMockNode<T>(source: T): T where T <: Node {
    (ASTCloner.Clone(source) as T) ?? throw IllegalStateException("mock AST clone changed node type")
}

// The mock library passes receivers, handlers and results as Option<T>.
// Both the constructor reference and the call need the instantiated type.
func MockOptionConstructor(optionTy: EnumTy, name: String): Decl {
    let decl = optionTy.decl ?? throw IllegalStateException("missing Option declaration")
    return LookupEnumMember(decl, name) ?? throw IllegalStateException("missing Option." + name)
}

func CreateMockSome(optionTy: EnumTy, value: Expr, types: TypeManager): CallExpr {
    let constructor = (MockOptionConstructor(optionTy, OPTION_VALUE_CTOR) as FuncDecl) ??
        throw IllegalStateException("expected Option.Some to be a function")
    let ref = CreateRefExpr(constructor)
    ref.SetTy(types.GetFunctionTy([optionTy.typeArgs[0]], optionTy))
    let call = CreateCallExpr(ref, ArrayList<FuncArg>([CreateFuncArg(value)]))
    call.resolvedFunction = constructor
    call.callKind = CallKind.CALL_DECLARED_FUNCTION
    call.SetTy(optionTy)
    return call
}

func CreateMockNone(optionTy: EnumTy): RefExpr {
    let constructor = MockOptionConstructor(optionTy, OPTION_NONE_CTOR)
    let ref = CreateRefExpr(constructor)
    ref.SetTy(optionTy)
    return ref
}

func CreateMockSomePattern(optionTy: EnumTy, utils: MockUtils, file: File): EnumPattern {
    let constructor = MockOptionConstructor(optionTy, OPTION_VALUE_CTOR)
    let pattern = EnumPattern()
    pattern.SetTy(MockSignatureOf(constructor).retTy)
    pattern.constructor = utils.CreateRefExprWithInstTys(
        constructor, ArrayList<Ty>([optionTy.typeArgs[0]]), OPTION_VALUE_CTOR, file)
    return pattern
}
