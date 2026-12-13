package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::option.GlobalOptions
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import cjcj::ast.{ClassDecl as AstClassDecl, ClassTy as AstClassTy, VarDecl as AstVarDecl, CreateLitConstExpr, LitConstKind}
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.PrimitiveTy as AstPrimitiveTy
import cjcj::ast.SrcIdentifier
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeKind as AstTypeKind

// Exercise the native expression translator with real, registered declaration IDs.
func TestInitializerTranslator(arena: ChirArenaPackage, chirTy: ArenaCHIRType, symbols: FaithfulAST2CHIRNodeMap,
    fn: FuncId): (Translator, ArenaBodyBuilder, BlockId) {
    let types = arena.typeArena
    let body = ChirFuncArena(types, functionId: fn)
    let emit = ArenaBodyBuilder(body, types, ArenaLocalInternPool(types))
    let translator = Translator(arena, chirTy.Fork(emit.pool), symbols, emit, fn, GlobalOptions(),
        ElementList(), ElementList(), None, None, None, None, ArenaFunctionValues(false), None, None)
    let entry = translator.BeginInitializer()
    return (translator, emit, entry)
}

@Test
public class OverflowDefaultTest {
    private func Host(builder: CHIRBuilder): Function {
        let context = builder.context
        let host = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "_CNoverflow4hostHv", srcCodeIdentifier: "host", packageName: "overflow")
        return host
    }

    private func OverflowDecl(name: String, isStatic: Bool): AstFuncDecl {
        let iface = AstInterfaceDecl()
        iface.identifier = SrcIdentifier("Num")
        let decl = AstFuncDecl()
        decl.identifier = SrcIdentifier(name)
        decl.outerDecl = iface
        let int64 = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        decl.SetTy(AstFuncTy(Array<AstTy>(1, repeat: int64), int64))
        if (isStatic) {
            decl.EnableAttr(AstAttribute.STATIC)
        }
        return decl
    }

    private func ClassWithMethod(builder: CHIRBuilder, name: String, isStatic: Bool): (ClassType, Function) {
        let context = builder.context
        let def = builder.CreateClassDef("overflow", "Num")
        let classTy = context.GetClassTy(def, ArrayList<Type>())
        def.SetType(classTy)
        let int64 = context.GetInt64Ty()
        let params = if (isStatic) {
            ArrayList<Type>([int64])
        } else {
            ArrayList<Type>([classTy, int64])
        }
        let method = builder.CreateFunction(context.GetFuncTy(params, int64), "_CN${name}",
            srcCodeIdentifier: name, packageName: "overflow")
        if (isStatic) {
            method.EnableAttr(Attribute.STATIC)
        }
        def.AddMethod(method)
        method.SetOuterDeclaredOrExtendedDef(def)
        return (classTy, method)
    }

    private func ObserveWrapper(isStatic: Bool, name: String): Int64 {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let fn = Host(builder)
        let (classTy, method) = ClassWithMethod(builder, name, isStatic)
        let int64 = context.GetInt64Ty()
        let decl = OverflowDecl(name, isStatic)
        let table = FaithfulAST2CHIRNodeMap()
        let types = ChirTypeArena()
        table.Set(decl, ArenaDeclRef.Func(types.ImportFunctionDecl(method)))
        let (translator, emit, block) = TestInitializerTranslator(ChirArenaPackage(types), ArenaCHIRType(types),
            table, types.ImportFunctionDecl(fn))
        var thisObj: Option<IrVal> = None
        if (!isStatic) { thisObj = emit.CreateIntConstant(types.GetInt64Ty(), 1, block) }
        let params = if (isStatic) {
            ArrayList<Type>([int64])
        } else {
            ArrayList<Type>([classTy, int64])
        }
        let owner = types.ImportType(classTy)
        let info = FaithfulInstCalleeInfo(owner, owner, ArrayList<ChirTypeId>(params.toArray().map(types.ImportType)),
            types.GetInt64Ty(), ArrayList<ChirTypeId>(), true, decl)
        let lambda = translator.WrapMemberMethodByLambda(decl, info, thisObj)
        let entry = emit.body.ReadGroup(emit.body.LambdaGroup(emit.DefExpr(lambda))).entry
        var expr = emit.body.ReadBlock(entry).firstExpr
        while (expr != ARENA_INVALID_ID) {
            let kind = ArenaKind(emit.body, expr)
            if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC) {
                let overflow = ArenaExprWords(emit.body, expr)[2]
                @Expect(emit.body.ReadValue(emit.body.Operand(expr, 0)).meta, types.ImportFunctionDecl(method))
                return Int64(overflow)
            }
            expr = emit.body.ReadLink(expr).next
        }
        throw IllegalStateException("wrapper has no invoke")
    }

    private func ObserveExplicit(isStatic: Bool, strategy: OverflowStrategy): Int64 {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let fn = Host(builder)
        let (classTy, method) = ClassWithMethod(builder, "+", isStatic)
        let int64 = context.GetInt64Ty()
        let decl = OverflowDecl("+", isStatic)
        let table = FaithfulAST2CHIRNodeMap()
        let types = ChirTypeArena()
        table.Set(decl, ArenaDeclRef.Func(types.ImportFunctionDecl(method)))
        let (translator, emit, block) = TestInitializerTranslator(ChirArenaPackage(types), ArenaCHIRType(types),
            table, types.ImportFunctionDecl(fn))
        let caller = emit.CreateIntConstant(types.GetInt64Ty(), 1, block)
        let params = if (isStatic) {
            ArrayList<Type>([int64])
        } else {
            ArrayList<Type>([classTy, int64])
        }
        let owner = types.ImportType(classTy)
        let info = FaithfulInstCalleeInfo(owner, owner, ArrayList<ChirTypeId>(params.toArray().map(types.ImportType)),
            types.GetInt64Ty(), ArrayList<ChirTypeId>(), true, decl)
        let call = translator.GenerateInvokeCallContext(info, caller, ArrayList<IrVal>(), strategy: strategy)
        return OverflowStrategyIndex(call.overflow)
    }

    @TestCase
    public func StaticOmitted(): Unit {
        @Expect(ObserveWrapper(true, "+"), OverflowStrategyIndex(OverflowStrategy.THROWING))
    }

    @TestCase
    public func InstanceOmitted(): Unit {
        @Expect(ObserveWrapper(false, "+"), OverflowStrategyIndex(OverflowStrategy.THROWING))
    }

    @TestCase
    public func NonOverflowOmitted(): Unit {
        @Expect(ObserveWrapper(false, "read"), OverflowStrategyIndex(OverflowStrategy.NA))
    }

    @TestCase
    public func StaticExplicitNA(): Unit {
        @Expect(ObserveExplicit(true, OverflowStrategy.NA), OverflowStrategyIndex(OverflowStrategy.NA))
    }

    @TestCase
    public func InstanceExplicitNA(): Unit {
        @Expect(ObserveExplicit(false, OverflowStrategy.NA), OverflowStrategyIndex(OverflowStrategy.NA))
    }

    @TestCase
    public func StaticExplicitWrapping(): Unit {
        @Expect(ObserveExplicit(true, OverflowStrategy.WRAPPING), OverflowStrategyIndex(OverflowStrategy.WRAPPING))
    }
}

@Test
class BackportInitializerTest {
    private func fieldInitializerReturnsItsActualType(cached: Bool): Unit {
        let fixture = ArenaASTFixture()
        let driver = fixture.Lowerer()
        let arena = driver.BuildArenaPackage(fixture.ast)
        let types = arena.typeArena
        let owner = AstClassDecl()
        owner.identifier = SrcIdentifier("Owner")
        owner.EnableAttr(AstAttribute.SPECIFIC)
        owner.SetTy(AstClassTy("Owner", owner, Array<AstTy>()))
        let field = AstVarDecl()
        field.identifier = SrcIdentifier("value")
        field.mangledName = "_CNvalue"
        field.outerDecl = Some(owner)
        let sourceType = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        field.SetTy(sourceType)
        field.initializer = Some(CreateLitConstExpr(LitConstKind.INTEGER, "42", sourceType))
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
        let def = types.ReserveDefinition(row)
        let receiverType = types.GetRefTy(types.GetClassTy(def, []))
        driver.chirType.SetGlobalNominalCache(owner, def)
        if (cached) {
            let signature = types.GetFuncTy([receiverType], types.GetBoolTy())
            let stale = driver.DeclareFunction(signature, "_CNvalue$varInit")
            // Deserialization captures declaration parameters only for bodiless functions.
            arena.wireMetadata.declarationParams.remove(stale)
            driver.deserializedFuncs[GLOBAL_VALUE_PREFIX + "_CNvalue$varInit"] = stale
        }
        let translator = driver.CreateNominalTranslator()
        let result = translator.TranslateVarInit(field).getOrThrow()
        @Expect(ReturnTypeOf(types, types.ReadFunction(result).signature), types.GetInt64Ty())
        let (bodyTranslator, emit, _) = TestInitializerTranslator(arena, driver.chirType, driver.globalCache, result)
        @Expect(bodyTranslator.RootParam(0).ty, receiverType)
        bodyTranslator.LowerMemberInitializer(field)
        bodyTranslator.FinishInitializer()
        emit.body.PatchProvisionalIds(emit.pool.CommitTo(types))
        let slot = emit.body.ReadGroup(emit.body.RootGroup()).returnValue
        @Expect(emit.body.ReadValue(slot).typeId, types.GetRefTy(types.GetInt64Ty()))
    }

    @TestCase
    func cachedCJMPInitializerUpdatesItsReturnSlot(): Unit {
        fieldInitializerReturnsItsActualType(true)
    }

    @TestCase
    func newCJMPInitializerUsesItsOwnReturnSlot(): Unit {
        fieldInitializerReturnsItsActualType(false)
    }
}
