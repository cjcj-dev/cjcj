package cjcj::chir

import std.collection.*
import cjcj::basic.{DiagCategory, DiagnosticEngine, DiagKindRefactor}
import cjcj::ast.{ClassDecl as AstClassDecl, ClassTy as AstClassTy, Ty as AstTy,
    VarDecl as AstVarDecl, Attribute as AstAttribute,
    TypeKind as AstTypeKind, PrimitiveTy as AstPrimitiveTy, CreateLitConstExpr, LitConstKind, SrcIdentifier}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BackportCHIR1129Test {
    @TestCase
    func joinDropsARelationMissingFromOnePredecessor(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let symbol = builder.CreateLocalVar(context.GetInt64Ty(), "bound", None)
        let numeric = ConstantRange(SInt(IntWidth.I64, 4), SInt(IntWidth.I64, 9))
        let bound = SymbolicBound(symbol, ConstantRange(SInt.Zero(IntWidth.I64)))
        let left = SIntRange(SIntDomain(numeric, ArrayList<SymbolicBound>([bound]), false))
        let right = SIntRange(SIntDomain(numeric, false))

        let changed = left.Join(right)
        @Assert(changed.isSome())
        let joined = (changed.getOrThrow().getOrThrow() as SIntRange).getOrThrow().GetVal()
        @Expect(joined.NumericBound().IsSame(numeric), true)
        @Expect(joined.FindSymbolicBound(symbol).isNone(), true)
    }

    @TestCase
    func joinConvergesWithIdenticalNumericBounds(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let symbol = builder.CreateLocalVar(context.GetInt64Ty(), "bound", None)
        let top = ConstantRange.Full(IntWidth.I64)
        let bound = SymbolicBound(symbol, ConstantRange(SInt.Zero(IntWidth.I64)))
        let constrained = SIntRange(SIntDomain(top, ArrayList<SymbolicBound>([bound]), false))
        let unconstrained = SIntRange(SIntDomain(top, false))
        @Expect(unconstrained.Join(constrained).isNone(), true)
    }

    private func VArrayBoundsErrors(index: Int64): Int64 {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("varray_bounds")
        let element = context.GetInt64Ty()
        let array = context.GetVArrayTy(element, 4u64)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([array]), context.GetUnitTy()), "probe")
        let arg = builder.CreateParameter(array, DebugLocation(), fn)
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let normal = builder.CreateBlock(body)
        let exceptional = builder.CreateBlock(body)
        let indexValue = builder.CreateConstant(element, IntLiteral(index), entry)
        entry.AppendExpression(indexValue)
        let call = IntrisicCallContext(kind: IntrinsicKind.VARRAY_GET,
            args: ArrayList<Value>([arg, indexValue.GetResult().getOrThrow()]))
        let probe = builder.CreateTryIntrinsic(element, call, normal, exceptional, entry)
        probe.SetDebugLocation(DebugLocation("varray_bounds.cj", 1u32, Position(1u32, 1u32), Position(1u32, 2u32)))
        entry.AppendExpression(probe)
        normal.AppendExpression(builder.CreateExit(None, normal))
        exceptional.AppendExpression(builder.CreateExit(None, exceptional))

        let diag = DiagnosticEngine()
        diag.SetIsEmitter(false)
        let analysis = AnalysisWrapper<RangeAnalysis, RangeDomain>(builder)
        analysis.RunOnPackage(pkg, false, 1, { f, b, _ => RangeAnalysis(f, b, diag) })
        @Assert(analysis.CheckFuncResult(fn).isSome())
        RangePropagation(builder, analysis, diag, false).RunOnPackage(pkg, false)
        var errors = 0
        for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            if (diagnostic.rKind == DiagKindRefactor.chir_idx_out_of_bounds) { errors++ }
        }
        return errors
    }

    @TestCase
    func throwingVArrayReadStillReportsUnreachableIndex(): Unit {
        @Expect(VArrayBoundsErrors(4), 1)
    }

    @TestCase
    func throwingVArrayReadAcceptsHighestValidIndex(): Unit {
        @Expect(VArrayBoundsErrors(3), 0)
    }

    @TestCase
    func invokeStaticSpecializationSeparatesReceivers(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetInt64Ty()), "_CNdispatch")
        let commonArgs = ArrayList<Type>([context.GetInt64Ty()])
        let first = builder.CreateClassDef("dispatch", "First")
        let second = builder.CreateClassDef("dispatch", "Second")
        let firstType = context.GetClassTy(first, ArrayList<Type>())
        first.SetType(firstType)
        let secondType = context.GetClassTy(second, ArrayList<Type>())
        second.SetType(secondType)
        let a = FuncCallContext(instTypeArgs: commonArgs, thisType: Some(firstType))
        let b = FuncCallContext(instTypeArgs: commonArgs, thisType: Some(secondType))
        let id = fn.GetIdentifierWithoutPrefix()
        @Expect(CreateInstFuncMangleName(id, fn, a, builder) != CreateInstFuncMangleName(id, fn, b, builder), true)
    }

    private func lambdaOpensRegion(exclave: Bool): Bool {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("exclave_fixture")
        let hostType = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let host = builder.CreateFunction(hostType, "host")
        let group = builder.CreateBlockGroup(host)
        host.InitBody(group)
        let block = builder.CreateBlock(group)
        group.SetEntryBlock(block)
        let cls = builder.CreateClassDef("exclave_fixture", "Value")
        let ty = context.GetClassTy(cls, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST))
        cls.SetType(ty)
        let allocTy = context.GetFuncTy(ArrayList<Type>(), ty)
        let alloc = builder.CreateFunction(allocTy, "new_local")
        let lambda = builder.CreateLambda(hostType, hostType, block, isLocalFunc: true)
        if (exclave) { lambda.EnableAttr(Attribute.EXCLAVE) }
        block.AppendExpression(lambda)
        block.AppendExpression(builder.CreateExit(None, block))
        let nested = builder.CreateBlockGroup(host)
        lambda.InitBody(nested)
        let nestedBlock = builder.CreateBlock(nested)
        nested.SetEntryBlock(nestedBlock)
        nestedBlock.AppendExpression(builder.CreateApply(ty, alloc, FuncCallContext(), nestedBlock))
        nestedBlock.AppendExpression(builder.CreateExit(None, nestedBlock))

        SetMemRegion(builder).RunOnPackage(pkg)
        for (expr in nestedBlock.GetExpressions()) {
            if (expr.GetExprKind() == ExprKind.START_REGION) { return true }
        }
        return false
    }

    @TestCase
    func exclaveLambdaUsesTheCallersRegion(): Unit {
        @Expect(lambdaOpensRegion(true), false)
    }

    @TestCase
    func ordinaryLambdaOwnsItsRegion(): Unit {
        @Expect(lambdaOpensRegion(false), true)
    }

    @TestCase
    func ordinaryLambdaReturningLocalEnumInsideExclaveOwnsRegion(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("nested_enum_fixture")
        let hostType = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let host = builder.CreateFunction(hostType, "host")
        let hostBody = builder.CreateBlockGroup(host)
        host.InitBody(hostBody)
        let hostEntry = builder.CreateBlock(hostBody)
        hostBody.SetEntryBlock(hostEntry)
        let exclave = builder.CreateExclave(hostEntry)
        hostEntry.AppendExpression(exclave)
        let exclaveBody = builder.CreateBlockGroup(host)
        exclave.AppendBlockGroup(exclaveBody)
        let exclaveEntry = builder.CreateBlock(exclaveBody)
        exclaveBody.SetEntryBlock(exclaveEntry)

        let enumDef = builder.CreateEnumDef("nested_enum_fixture", "Payload")
        let enumTy = context.GetEnumTy(enumDef, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST))
        enumDef.SetType(enumTy)
        let payload = ArrayList<Type>([context.GetInt64Ty()])
        enumDef.AddCtor(EnumCtorInfo("Value", payload, funcType: Some(context.GetFuncTy(payload, enumTy))))
        let lambdaTy = context.GetFuncTy(ArrayList<Type>([enumTy]), enumTy)
        let lambda = builder.CreateLambda(lambdaTy, lambdaTy, exclaveEntry, isLocalFunc: true)
        exclaveEntry.AppendExpression(lambda)
        exclaveEntry.AppendExpression(builder.CreateExit(None, exclaveEntry))

        let lambdaBody = builder.CreateBlockGroup(host)
        lambda.InitBody(lambdaBody)
        let lambdaEntry = builder.CreateBlock(lambdaBody)
        lambdaBody.SetEntryBlock(lambdaEntry)
        let arg = builder.CreateParameter(enumTy, DebugLocation(), lambda)
        lambda.AddParam(arg)
        let result = builder.CreateAllocate(context.GetRefTy(enumTy), enumTy, lambdaEntry)
        lambdaEntry.AppendExpression(result)
        let slot = result.GetResult().getOrThrow()
        lambda.SetReturnValue(slot)
        lambdaEntry.AppendExpression(builder.CreateStore(arg, slot, lambdaEntry))
        lambdaEntry.AppendExpression(builder.CreateExit(None, lambdaEntry))

        SetMemRegion(builder).RunOnPackage(pkg)
        let expressions = lambdaEntry.GetExpressions()
        @Expect(expressions[0].GetExprKind(), ExprKind.START_REGION)
        @Expect(expressions[expressions.size - 2].GetExprKind(), ExprKind.END_REGION)
    }

    private func fieldInitializerReturnsItsActualType(cached: Bool): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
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
        let def = builder.CreateClassDef("cjmp", "Owner")
        let receiverType = context.GetClassTy(def, ArrayList<Type>())
        def.SetType(receiverType)
        let chirTypes = CHIRType(builder, CHIRTypeCache())
        chirTypes.SetGlobalNominalCache(owner, def)
        let deserialized = HashMap<String, Value>()
        if (cached) {
            let staleType = context.GetFuncTy(ArrayList<Type>([receiverType]), context.GetBoolTy())
            let stale = builder.CreateFunction(staleType, "_CNvalue$varInit")
            let _ = builder.CreateParameter(receiverType, DebugLocation(), stale)
            deserialized[GLOBAL_VALUE_PREFIX + "_CNvalue$varInit"] = stale
        }
        let translator = Translator(builder, chirTypes, FaithfulAST2CHIRNodeMap(), deserializedVals: deserialized)
        let result = translator.TranslateVarInit(field).getOrThrow()
        @Expect(result.GetReturnType().getOrThrow() == context.GetInt64Ty(), true)
        @Expect(result.GetReturnValue().getOrThrow().GetType().getOrThrow().StripAllRefs() == context.GetInt64Ty(),
            true)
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
