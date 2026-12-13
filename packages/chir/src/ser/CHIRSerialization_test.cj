package cjcj::chir.ser

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.{CJC_ABORT, OverflowStrategy}

private func DeSerialize(strategy: UInt8): OverflowStrategy {
    if (strategy == CHIRFB_OVERFLOW_STRATEGY_NA) {
        return OverflowStrategy.NA
    }
    if (strategy == CHIRFB_OVERFLOW_STRATEGY_WRAPPING) {
        return OverflowStrategy.WRAPPING
    }
    if (strategy == CHIRFB_OVERFLOW_STRATEGY_THROWING) {
        return OverflowStrategy.THROWING
    }
    if (strategy == CHIRFB_OVERFLOW_STRATEGY_SATURATING) {
        return OverflowStrategy.SATURATING
    }
    CJC_ABORT()
    return OverflowStrategy.NA
}

private func Serialize(strategy: OverflowStrategy): UInt8 {
    return match (strategy) {
        case OverflowStrategy.NA => CHIRFB_OVERFLOW_STRATEGY_NA
        case OverflowStrategy.WRAPPING => CHIRFB_OVERFLOW_STRATEGY_WRAPPING
        case OverflowStrategy.THROWING => CHIRFB_OVERFLOW_STRATEGY_THROWING
        case OverflowStrategy.SATURATING => CHIRFB_OVERFLOW_STRATEGY_SATURATING
        case _ =>
            CJC_ABORT()
            CHIRFB_OVERFLOW_STRATEGY_NA
    }
}

@Test
public class CHIRDeSerialzierTest {
    @TestCase
    public func OverflowStrategyEnum(): Unit {
        @Expect(DeSerialize(CHIRFB_OVERFLOW_STRATEGY_NA), OverflowStrategy.NA)
        @Expect(DeSerialize(CHIRFB_OVERFLOW_STRATEGY_WRAPPING), OverflowStrategy.WRAPPING)
        @Expect(DeSerialize(CHIRFB_OVERFLOW_STRATEGY_THROWING), OverflowStrategy.THROWING)
        @Expect(DeSerialize(CHIRFB_OVERFLOW_STRATEGY_SATURATING), OverflowStrategy.SATURATING)
        @Expect(Serialize(OverflowStrategy.NA), CHIRFB_OVERFLOW_STRATEGY_NA)
        @Expect(Serialize(OverflowStrategy.WRAPPING), CHIRFB_OVERFLOW_STRATEGY_WRAPPING)
        @Expect(Serialize(OverflowStrategy.THROWING), CHIRFB_OVERFLOW_STRATEGY_THROWING)
        @Expect(Serialize(OverflowStrategy.SATURATING), CHIRFB_OVERFLOW_STRATEGY_SATURATING)
    }
}

// b77d9fda CHIRSerialzierTest.cpp:582 and CHIRDeSerialzierTest.cpp:520.
// The mapping assertions consume bytes from the production serializer.
@Test
public class ExpressionFamilySerializationTest {
    @TestCase
    public func DistinctCastTags(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "cast_tags")
        let fn = SerFunction(pkg, "cast_tags", types.GetFuncTy([], types.GetUnitTy()))
        types.SetPackageInitFuncIds(fn, fn)
        let f = SerBody(pkg, fn)
        let source = f.b.CreateIntConstant(types.GetInt32Ty(), 7, f.entry)
        let owner = SerNominal(pkg, CustomDefKind.TYPE_CLASS, "A")
        let classRef = types.GetRefTy(types.ReadDefinition(owner).typeId)
        let classSource = f.b.CreateNullConstant(classRef, f.entry)
        let classCast = f.b.DefExpr(f.b.CreateClassStaticCast(classRef, classSource, f.entry))
        let numericCast = f.b.DefExpr(f.b.CreateNumericCast(types.GetInt64Ty(), source, f.entry))
        f.b.CreateExit(None, f.entry)
        f.Finish()
        let nativeBytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(pkg))
        let bytes = Array<UInt8>(nativeBytes.size, { i => unsafe { nativeBytes.GetBufferPointer().read(i) } })
        nativeBytes.close()
        let serialized = GetCHIRPackage(bytes)
        let expressions = serialized.GetExprs().getOrThrow()
        let kinds = serialized.GetExprs_type().getOrThrow()
        var classTags: Int64 = 0
        var numericTags: Int64 = 0
        for (index in 0u32..expressions.size()) {
            let unionKind = kinds.Get(index, 0u8)
            let position = (expressions.Get(index) as Int64).getOrThrow()
            if (unionKind == CHIRFB_EXPRESSION_ELEM_EXPRESSION) {
                let expr = PackageFormat_Expression(bytes, position)
                if (expr.GetKind() == CHIRFB_CHIR_EXPR_KIND_STATIC_CAST) { classTags++ }
            } else if (unionKind == CHIRFB_EXPRESSION_ELEM_NUMERIC_CAST_BASE) {
                let expr = PackageFormat_NumericCastBase(bytes, position)
                if (expr.GetBase().getOrThrow().GetKind() == CHIRFB_CHIR_EXPR_KIND_NUMERIC_CAST) { numericTags++ }
            }
        }
        println("ASSERT_CAST_TAGS class=${classTags} numeric=${numericTags}")
        @Expect(classTags, 1)
        @Expect(numericTags, 1)
        let restored = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(ArenaKind(restored, classCast), ExprKind.CLASS_STATIC_CAST)
        @Expect(ArenaKind(restored, numericCast), ExprKind.NUMERIC_CAST)
        @Expect(restored.Payload(classCast).len, 0u32)
        @Expect(restored.Payload(numericCast).len, 1u32)
    }
}

@Test
public class TryKindRenameTest {
    @TestCase
    public func TryApplyDisplayName(): Unit {
        let name = ExprKindName(ExprKind.TRY_APPLY)
        println("TRY_APPLY_NAME_ASSERT_RAN name=${name}")
        @Expect(name, "TryApply")
        @Expect(ExprKindIndex(ExprKind.TRY_APPLY), 5)
    }

    @TestCase
    public func TryKindNamesMatchUpstream(): Unit {
        @Expect(ExprKindName(ExprKind.TRY_INVOKE), "TryInvoke")
        @Expect(ExprKindName(ExprKind.TRY_INVOKESTATIC), "TryInvokeStatic")
        @Expect(ExprKindName(ExprKind.TRY_NEG), "TryNeg")
        @Expect(ExprKindName(ExprKind.TRY_ADD), "TryAdd")
        @Expect(ExprKindName(ExprKind.TRY_SUB), "TrySub")
        @Expect(ExprKindName(ExprKind.TRY_MUL), "TryMul")
        @Expect(ExprKindName(ExprKind.TRY_DIV), "TryDiv")
        @Expect(ExprKindName(ExprKind.TRY_MOD), "TryMod")
        @Expect(ExprKindName(ExprKind.TRY_EXP), "TryExp")
        @Expect(ExprKindName(ExprKind.TRY_LSHIFT), "TryLShift")
        @Expect(ExprKindName(ExprKind.TRY_RSHIFT), "TryRShift")
        @Expect(ExprKindName(ExprKind.TRY_SPAWN), "TrySpawn")
        @Expect(ExprKindName(ExprKind.TRY_NUMERIC_CAST), "TryNumericCast")
        @Expect(ExprKindName(ExprKind.TRY_INTRINSIC), "TryIntrinsic")
        @Expect(ExprKindName(ExprKind.TRY_ALLOCATE), "TryAllocate")
        @Expect(ExprKindName(ExprKind.TRY_RAW_ARRAY_ALLOCATE), "TryRawArrayAllocate")
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_APPLY, 5u8)
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_INVOKE, 6u8)
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_NEG, 13u8)
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_ADD, 14u8)
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_R_SHIFT, 21u8)
        @Expect(CHIRFB_CHIR_EXPR_KIND_TRY_RAW_ARRAY_ALLOCATE, 12u8)
    }

    @TestCase
    public func TryNegWireOrdinalUnchanged(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "try_neg_wire")
        let fn = SerFunction(pkg, "try_neg_wire", types.GetFuncTy([], types.GetUnitTy()))
        types.SetPackageInitFuncIds(fn, fn)
        let f = SerBody(pkg, fn)
        let normal = f.b.CreateBlock(f.group)
        let error = f.b.CreateBlock(f.group)
        let value = f.b.CreateIntConstant(types.GetInt64Ty(), 7, f.entry)
        let neg = f.b.DefExpr(f.b.CreateTryUnaryExpression(value.ty, ExprKind.NEG, value, normal, error, f.entry))
        f.b.CreateExit(None, normal)
        f.b.CreateExit(None, error)
        f.Finish()
        let nativeBytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(pkg))
        let bytes = Array<UInt8>(nativeBytes.size, { i => unsafe { nativeBytes.GetBufferPointer().read(i) } })
        nativeBytes.close()
        let serialized = GetCHIRPackage(bytes)
        let expressions = serialized.GetExprs().getOrThrow()
        let kinds = serialized.GetExprs_type().getOrThrow()
        var tryNegTags: Int64 = 0
        for (index in 0u32..expressions.size()) {
            let unionKind = kinds.Get(index, 0u8)
            let position = (expressions.Get(index) as Int64).getOrThrow()
            if (unionKind == CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE) {
                let expr = PackageFormat_UnaryExpressionBase(bytes, position)
                if (expr.GetBase().getOrThrow().GetKind() == CHIRFB_CHIR_EXPR_KIND_TRY_NEG) {
                    tryNegTags++
                }
            }
        }
        println("TRY_NEG_WIRE_ASSERT_RAN tags=${tryNegTags} ordinal=${CHIRFB_CHIR_EXPR_KIND_TRY_NEG}")
        @Expect(tryNegTags, 1)
        let restored = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(ArenaKind(restored, neg), ExprKind.TRY_NEG)
        @Expect(restored.FirstSuccessor(neg), 1u32)
        @Expect(restored.OperandCount(neg), 3u32)
    }
}
