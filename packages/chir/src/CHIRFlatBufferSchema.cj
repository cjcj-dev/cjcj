package cjcj::chir

import cjcj::flatbuffers.ReadScalar

func GetCHIRPackage(data: Array<UInt8>): PackageFormat_CHIRPackage {
    return PackageFormat_CHIRPackage(data, Int64(ReadScalar(data, 0, 0u32)))
}

// SourceExpr enum ordinals. PackageFormat.fbs:90-100; PackageFormat_generated.h:360-372.
const CHIRFB_SOURCE_EXPR_OTHER: UInt8 = 9u8

// Linkage enum ordinals. PackageFormat.fbs:135-141; PackageFormat_generated.h:411-419.
const CHIRFB_LINKAGE_WEAK_ODR: Int16 = 0
const CHIRFB_LINKAGE_EXTERNAL: Int16 = 1
const CHIRFB_LINKAGE_INTERNAL: Int16 = 2
const CHIRFB_LINKAGE_LINKONCE_ODR: Int16 = 3
const CHIRFB_LINKAGE_EXTERNAL_WEAK: Int16 = 4

// OverflowStrategy enum ordinals. PackageFormat.fbs:179-185; PackageFormat_generated.h:486-494.
const CHIRFB_OVERFLOW_STRATEGY_NA: UInt8 = 0u8
const CHIRFB_OVERFLOW_STRATEGY_WRAPPING: UInt8 = 1u8
const CHIRFB_OVERFLOW_STRATEGY_THROWING: UInt8 = 2u8
const CHIRFB_OVERFLOW_STRATEGY_SATURATING: UInt8 = 3u8

// Annotation union tags. PackageFormat.fbs:219-233; PackageFormat_generated.h:525-542.
public const CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND: UInt8 = 1u8
const CHIRFB_ANNOTATION_NEED_CHECK_CAST: UInt8 = 2u8
const CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING: UInt8 = 3u8
const CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN: UInt8 = 4u8
const CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS: UInt8 = 5u8
const CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC: UInt8 = 6u8
const CHIRFB_ANNOTATION_LINK_TYPE_INFO: UInt8 = 7u8
const CHIRFB_ANNOTATION_SKIP_CHECK: UInt8 = 8u8
public const CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO: UInt8 = 9u8
const CHIRFB_ANNOTATION_ENUM_CASE_INDEX: UInt8 = 10u8
const CHIRFB_ANNOTATION_VIR_METHOD_OFFSET: UInt8 = 11u8
const CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD: UInt8 = 12u8
const CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE: UInt8 = 13u8
const CHIRFB_ANNOTATION_MATCH_CASE_ID: UInt8 = 14u8
const CHIRFB_ANNOTATION_MAX: UInt8 = 14u8

// CHIRExprKind enum ordinals. PackageFormat.fbs:496-589; PackageFormat_generated.h:848-929.
const CHIRFB_CHIR_EXPR_KIND_GOTO: UInt8 = 1u8
const CHIRFB_CHIR_EXPR_KIND_BRANCH: UInt8 = 2u8
const CHIRFB_CHIR_EXPR_KIND_MULTI_BRANCH: UInt8 = 3u8
const CHIRFB_CHIR_EXPR_KIND_EXIT: UInt8 = 4u8
const CHIRFB_CHIR_EXPR_KIND_TRY_APPLY: UInt8 = 5u8
const CHIRFB_CHIR_EXPR_KIND_TRY_INVOKE: UInt8 = 6u8
const CHIRFB_CHIR_EXPR_KIND_TRY_INTRINSIC: UInt8 = 7u8
const CHIRFB_CHIR_EXPR_KIND_RAISE_EXCEPTION: UInt8 = 8u8
const CHIRFB_CHIR_EXPR_KIND_TRY_SPAWN: UInt8 = 9u8
const CHIRFB_CHIR_EXPR_KIND_TRY_NUMERIC_CAST: UInt8 = 10u8
const CHIRFB_CHIR_EXPR_KIND_TRY_ALLOCATE: UInt8 = 11u8
const CHIRFB_CHIR_EXPR_KIND_TRY_RAW_ARRAY_ALLOCATE: UInt8 = 12u8
const CHIRFB_CHIR_EXPR_KIND_TRY_NEG: UInt8 = 13u8
const CHIRFB_CHIR_EXPR_KIND_TRY_ADD: UInt8 = 14u8
const CHIRFB_CHIR_EXPR_KIND_TRY_SUB: UInt8 = 15u8
const CHIRFB_CHIR_EXPR_KIND_TRY_MUL: UInt8 = 16u8
const CHIRFB_CHIR_EXPR_KIND_TRY_DIV: UInt8 = 17u8
const CHIRFB_CHIR_EXPR_KIND_TRY_MOD: UInt8 = 18u8
const CHIRFB_CHIR_EXPR_KIND_TRY_EXP: UInt8 = 19u8
const CHIRFB_CHIR_EXPR_KIND_TRY_L_SHIFT: UInt8 = 20u8
const CHIRFB_CHIR_EXPR_KIND_TRY_R_SHIFT: UInt8 = 21u8
const CHIRFB_CHIR_EXPR_KIND_NEG: UInt8 = 22u8
const CHIRFB_CHIR_EXPR_KIND_NOT: UInt8 = 23u8
const CHIRFB_CHIR_EXPR_KIND_BIT_NOT: UInt8 = 24u8
const CHIRFB_CHIR_EXPR_KIND_ADD: UInt8 = 25u8
const CHIRFB_CHIR_EXPR_KIND_SUB: UInt8 = 26u8
const CHIRFB_CHIR_EXPR_KIND_MUL: UInt8 = 27u8
const CHIRFB_CHIR_EXPR_KIND_DIV: UInt8 = 28u8
const CHIRFB_CHIR_EXPR_KIND_MOD: UInt8 = 29u8
const CHIRFB_CHIR_EXPR_KIND_EXP: UInt8 = 30u8
const CHIRFB_CHIR_EXPR_KIND_L_SHIFT: UInt8 = 31u8
const CHIRFB_CHIR_EXPR_KIND_R_SHIFT: UInt8 = 32u8
const CHIRFB_CHIR_EXPR_KIND_BIT_AND: UInt8 = 33u8
const CHIRFB_CHIR_EXPR_KIND_BIT_OR: UInt8 = 34u8
const CHIRFB_CHIR_EXPR_KIND_BIT_XOR: UInt8 = 35u8
const CHIRFB_CHIR_EXPR_KIND_LT: UInt8 = 36u8
const CHIRFB_CHIR_EXPR_KIND_GT: UInt8 = 37u8
const CHIRFB_CHIR_EXPR_KIND_LE: UInt8 = 38u8
const CHIRFB_CHIR_EXPR_KIND_GE: UInt8 = 39u8
const CHIRFB_CHIR_EXPR_KIND_EQUAL: UInt8 = 40u8
const CHIRFB_CHIR_EXPR_KIND_NOT_EQUAL: UInt8 = 41u8
const CHIRFB_CHIR_EXPR_KIND_AND: UInt8 = 42u8
const CHIRFB_CHIR_EXPR_KIND_OR: UInt8 = 43u8
const CHIRFB_CHIR_EXPR_KIND_STATIC_CAST: UInt8 = 44u8
const CHIRFB_CHIR_EXPR_KIND_BOX: UInt8 = 45u8
const CHIRFB_CHIR_EXPR_KIND_UNBOX_TO_VALUE: UInt8 = 46u8
const CHIRFB_CHIR_EXPR_KIND_UNBOX_TO_REF: UInt8 = 47u8
const CHIRFB_CHIR_EXPR_KIND_NUMERIC_CAST: UInt8 = 48u8
const CHIRFB_CHIR_EXPR_KIND_CAST_TO_CONCRETE: UInt8 = 49u8
const CHIRFB_CHIR_EXPR_KIND_CAST_TO_GENERIC: UInt8 = 50u8
const CHIRFB_CHIR_EXPR_KIND_ALLOCATE: UInt8 = 51u8
const CHIRFB_CHIR_EXPR_KIND_LOAD: UInt8 = 52u8
const CHIRFB_CHIR_EXPR_KIND_STORE: UInt8 = 53u8
const CHIRFB_CHIR_EXPR_KIND_GET_ELEMENT_BY_NAME: UInt8 = 54u8
const CHIRFB_CHIR_EXPR_KIND_GET_ELEMENT_REF: UInt8 = 55u8
const CHIRFB_CHIR_EXPR_KIND_STORE_ELEMENT_BY_NAME: UInt8 = 56u8
const CHIRFB_CHIR_EXPR_KIND_STORE_ELEMENT_REF: UInt8 = 57u8
const CHIRFB_CHIR_EXPR_KIND_FIELD: UInt8 = 58u8
const CHIRFB_CHIR_EXPR_KIND_FIELD_BY_NAME: UInt8 = 59u8
const CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_ALLOCATE: UInt8 = 60u8
const CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_LITERAL_INIT: UInt8 = 61u8
const CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_INIT_BY_VALUE: UInt8 = 62u8
const CHIRFB_CHIR_EXPR_KIND_V_ARRAY_EXPR: UInt8 = 63u8
const CHIRFB_CHIR_EXPR_KIND_V_ARRAY_BUILDER: UInt8 = 64u8
const CHIRFB_CHIR_EXPR_KIND_CONSTANT: UInt8 = 65u8
const CHIRFB_CHIR_EXPR_KIND_DEBUG: UInt8 = 66u8
const CHIRFB_CHIR_EXPR_KIND_TUPLE: UInt8 = 67u8
const CHIRFB_CHIR_EXPR_KIND_INSTANCE_OF: UInt8 = 68u8
const CHIRFB_CHIR_EXPR_KIND_GET_EXCEPTION: UInt8 = 69u8
const CHIRFB_CHIR_EXPR_KIND_SPAWN: UInt8 = 70u8
const CHIRFB_CHIR_EXPR_KIND_LAMBDA: UInt8 = 71u8
const CHIRFB_CHIR_EXPR_KIND_GET_INSTANTIATE_VALUE: UInt8 = 72u8
const CHIRFB_CHIR_EXPR_KIND_APPLY: UInt8 = 73u8
const CHIRFB_CHIR_EXPR_KIND_INVOKE: UInt8 = 74u8
const CHIRFB_CHIR_EXPR_KIND_INTRINSIC: UInt8 = 75u8
const CHIRFB_CHIR_EXPR_KIND_GET_RTTI: UInt8 = 76u8
const CHIRFB_CHIR_EXPR_KIND_GET_RTTI_STATIC: UInt8 = 77u8
const CHIRFB_CHIR_EXPR_KIND_EXCLAVE: UInt8 = 78u8
const CHIRFB_CHIR_EXPR_KIND_START_REGION: UInt8 = 79u8
const CHIRFB_CHIR_EXPR_KIND_END_REGION: UInt8 = 80u8

// IntrinsicKind enum ordinals. PackageFormat.fbs:591-1028; PackageFormat_generated.h:1106-1471.
const CHIRFB_INTRINSIC_KIND_FILL_IN_STACK_TRACE: UInt16 = 24u16
const CHIRFB_INTRINSIC_KIND_EXCLUSIVE_SCOPE: UInt16 = 361u16
const CHIRFB_INTRINSIC_KIND_CANONICALIZE_STRING_BACKING: UInt16 = 362u16
const CHIRFB_INTRINSIC_KIND_REGISTER_FINALIZER: UInt16 = 367u16
const CHIRFB_INTRINSIC_KIND_MAX: UInt16 = 367u16

// TypeElem union tags. PackageFormat.fbs:1164-1171; PackageFormat_generated.h:2216-2226.
const CHIRFB_TYPE_ELEM_TYPE: UInt8 = 1u8
const CHIRFB_TYPE_ELEM_RAW_ARRAY_TYPE: UInt8 = 2u8
const CHIRFB_TYPE_ELEM_V_ARRAY_TYPE: UInt8 = 3u8
const CHIRFB_TYPE_ELEM_FUNC_TYPE: UInt8 = 4u8
const CHIRFB_TYPE_ELEM_CUSTOM_TYPE: UInt8 = 5u8
const CHIRFB_TYPE_ELEM_GENERIC_TYPE: UInt8 = 6u8
const CHIRFB_TYPE_ELEM_MAX: UInt8 = 6u8

// CustomTypeDefElem union tags. PackageFormat.fbs:1173-1178; PackageFormat_generated.h:2292-2300.
const CHIRFB_CUSTOM_TYPE_DEF_ELEM_ENUM_DEF: UInt8 = 1u8
const CHIRFB_CUSTOM_TYPE_DEF_ELEM_STRUCT_DEF: UInt8 = 2u8
const CHIRFB_CUSTOM_TYPE_DEF_ELEM_CLASS_DEF: UInt8 = 3u8
const CHIRFB_CUSTOM_TYPE_DEF_ELEM_EXTEND_DEF: UInt8 = 4u8
const CHIRFB_CUSTOM_TYPE_DEF_ELEM_MAX: UInt8 = 4u8

// ExpressionElem union tags. PackageFormat.fbs:1180-1204; PackageFormat_generated.h:2354-2381.
const CHIRFB_EXPRESSION_ELEM_EXPRESSION: UInt8 = 1u8
const CHIRFB_EXPRESSION_ELEM_ALLOCATE_BASE: UInt8 = 2u8
const CHIRFB_EXPRESSION_ELEM_APPLY_BASE: UInt8 = 3u8
const CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE: UInt8 = 4u8
const CHIRFB_EXPRESSION_ELEM_BRANCH: UInt8 = 5u8
const CHIRFB_EXPRESSION_ELEM_DEBUG: UInt8 = 6u8
const CHIRFB_EXPRESSION_ELEM_FIELD: UInt8 = 7u8
const CHIRFB_EXPRESSION_ELEM_FIELD_BY_NAME: UInt8 = 8u8
const CHIRFB_EXPRESSION_ELEM_GET_ELEMENT_BY_NAME: UInt8 = 9u8
const CHIRFB_EXPRESSION_ELEM_GET_ELEMENT_REF: UInt8 = 10u8
const CHIRFB_EXPRESSION_ELEM_GET_INSTANTIATE_VALUE: UInt8 = 11u8
const CHIRFB_EXPRESSION_ELEM_GET_RTTI_STATIC: UInt8 = 12u8
const CHIRFB_EXPRESSION_ELEM_INSTANCE_OF: UInt8 = 13u8
const CHIRFB_EXPRESSION_ELEM_INTRINSIC_BASE: UInt8 = 14u8
const CHIRFB_EXPRESSION_ELEM_INVOKE_BASE: UInt8 = 15u8
const CHIRFB_EXPRESSION_ELEM_LAMBDA: UInt8 = 16u8
const CHIRFB_EXPRESSION_ELEM_MULTI_BRANCH: UInt8 = 17u8
const CHIRFB_EXPRESSION_ELEM_NUMERIC_CAST_BASE: UInt8 = 18u8
const CHIRFB_EXPRESSION_ELEM_RAW_ARRAY_ALLOCATE_BASE: UInt8 = 19u8
const CHIRFB_EXPRESSION_ELEM_SPAWN_BASE: UInt8 = 20u8
const CHIRFB_EXPRESSION_ELEM_STORE_ELEMENT_BY_NAME: UInt8 = 21u8
const CHIRFB_EXPRESSION_ELEM_STORE_ELEMENT_REF: UInt8 = 22u8
const CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE: UInt8 = 23u8
const CHIRFB_EXPRESSION_ELEM_MAX: UInt8 = 23u8

// ValueElem union tags. PackageFormat.fbs:1206-1220; PackageFormat_generated.h:2549-2566.
const CHIRFB_VALUE_ELEM_BOOL_LITERAL: UInt8 = 1u8
const CHIRFB_VALUE_ELEM_RUNE_LITERAL: UInt8 = 2u8
const CHIRFB_VALUE_ELEM_STRING_LITERAL: UInt8 = 3u8
const CHIRFB_VALUE_ELEM_INT_LITERAL: UInt8 = 4u8
const CHIRFB_VALUE_ELEM_FLOAT_LITERAL: UInt8 = 5u8
const CHIRFB_VALUE_ELEM_UNIT_LITERAL: UInt8 = 6u8
const CHIRFB_VALUE_ELEM_NULL_LITERAL: UInt8 = 7u8
const CHIRFB_VALUE_ELEM_PARAMETER: UInt8 = 8u8
const CHIRFB_VALUE_ELEM_LOCAL_VAR: UInt8 = 9u8
const CHIRFB_VALUE_ELEM_GLOBAL_VAR: UInt8 = 10u8
const CHIRFB_VALUE_ELEM_FUNCTION: UInt8 = 11u8
const CHIRFB_VALUE_ELEM_BLOCK: UInt8 = 12u8
const CHIRFB_VALUE_ELEM_BLOCK_GROUP: UInt8 = 13u8
const CHIRFB_VALUE_ELEM_MAX: UInt8 = 13u8

// Type table field slot offsets. PackageFormat.fbs:102-105;
// PackageFormat_generated.h:2748-2751 (Type::FlatBuffersVTableOffset).
const CHIRFB_TYPE_VT_KIND: UInt16 = 4u16
const CHIRFB_TYPE_VT_ARGTYS: UInt16 = 6u16
const CHIRFB_TYPE_VT_MODAL: UInt16 = 8u16
const CHIRFB_MODAL_INFO_VT_LOCAL: UInt16 = 4u16

// RawArrayType table field slot offsets. PackageFormat.fbs:107-110;
// PackageFormat_generated.h:2811-2814 (RawArrayType::FlatBuffersVTableOffset).
const CHIRFB_RAW_ARRAY_TYPE_VT_BASE: UInt16 = 4u16
const CHIRFB_RAW_ARRAY_TYPE_VT_DIMS: UInt16 = 6u16

// VArrayType table field slot offsets. PackageFormat.fbs:112-115;
// PackageFormat_generated.h:2863-2866 (VArrayType::FlatBuffersVTableOffset).
const CHIRFB_V_ARRAY_TYPE_VT_BASE: UInt16 = 4u16
const CHIRFB_V_ARRAY_TYPE_VT_SIZE: UInt16 = 6u16

// FuncType table field slot offsets. PackageFormat.fbs:117-121;
// PackageFormat_generated.h:2915-2919 (FuncType::FlatBuffersVTableOffset).
const CHIRFB_FUNC_TYPE_VT_BASE: UInt16 = 4u16
const CHIRFB_FUNC_TYPE_VT_ISCFUNCTYPE: UInt16 = 6u16
const CHIRFB_FUNC_TYPE_VT_HASVARARG: UInt16 = 8u16

// CustomType table field slot offsets. PackageFormat.fbs:123-126;
// PackageFormat_generated.h:2977-2980 (CustomType::FlatBuffersVTableOffset).
const CHIRFB_CUSTOM_TYPE_VT_BASE: UInt16 = 4u16
const CHIRFB_CUSTOM_TYPE_VT_CUSTOMTYPEDEF: UInt16 = 6u16

// GenericType table field slot offsets. PackageFormat.fbs:128-133;
// PackageFormat_generated.h:3029-3034 (GenericType::FlatBuffersVTableOffset).
const CHIRFB_GENERIC_TYPE_VT_BASE: UInt16 = 4u16
const CHIRFB_GENERIC_TYPE_VT_IDENTIFIER: UInt16 = 6u16
const CHIRFB_GENERIC_TYPE_VT_SRCCODEIDENTIFIER: UInt16 = 8u16
const CHIRFB_GENERIC_TYPE_VT_UPPERBOUNDS: UInt16 = 10u16

// Pos table field slot offsets. PackageFormat.fbs:143-146;
// PackageFormat_generated.h:3121-3124 (Pos::FlatBuffersVTableOffset).
const CHIRFB_POS_VT_LINE: UInt16 = 4u16
const CHIRFB_POS_VT_COLUMN: UInt16 = 6u16

// DebugLocation table field slot offsets. PackageFormat.fbs:148-154;
// PackageFormat_generated.h:3172-3178 (DebugLocation::FlatBuffersVTableOffset).
const CHIRFB_DEBUG_LOCATION_VT_FILEPATH: UInt16 = 4u16
const CHIRFB_DEBUG_LOCATION_VT_FILEID: UInt16 = 6u16
const CHIRFB_DEBUG_LOCATION_VT_BEGINPOS: UInt16 = 8u16
const CHIRFB_DEBUG_LOCATION_VT_ENDPOS: UInt16 = 10u16
const CHIRFB_DEBUG_LOCATION_VT_SCOPE: UInt16 = 12u16

// LinkTypeInfo table field slot offsets. PackageFormat.fbs:156-158;
// PackageFormat_generated.h:3275-3277 (LinkTypeInfo::FlatBuffersVTableOffset).
const CHIRFB_LINK_TYPE_INFO_VT_LINKAGE: UInt16 = 4u16

// SkipCheck table field slot offsets. PackageFormat.fbs:167-169;
// PackageFormat_generated.h:3316-3318 (SkipCheck::FlatBuffersVTableOffset).
const CHIRFB_SKIP_CHECK_VT_SKIPKIND: UInt16 = 4u16

// NeedCheckArrayBound table field slot offsets. PackageFormat.fbs:171-173;
// PackageFormat_generated.h:3357-3359 (NeedCheckArrayBound::FlatBuffersVTableOffset).
const CHIRFB_NEED_CHECK_ARRAY_BOUND_VT_NEED: UInt16 = 4u16

// NeedCheckCast table field slot offsets. PackageFormat.fbs:175-177;
// PackageFormat_generated.h:3398-3400 (NeedCheckCast::FlatBuffersVTableOffset).
const CHIRFB_NEED_CHECK_CAST_VT_NEED: UInt16 = 4u16

// NeverOverflowInfo table field slot offsets. PackageFormat.fbs:187-189;
// PackageFormat_generated.h:3439-3441 (NeverOverflowInfo::FlatBuffersVTableOffset).
const CHIRFB_NEVER_OVERFLOW_INFO_VT_NEVEROVERFLOW: UInt16 = 4u16

// GeneratedFromForIn table field slot offsets. PackageFormat.fbs:191-193;
// PackageFormat_generated.h:3480-3482 (GeneratedFromForIn::FlatBuffersVTableOffset).
const CHIRFB_GENERATED_FROM_FOR_IN_VT_VALUE: UInt16 = 4u16

// IsAutoEnvClass table field slot offsets. PackageFormat.fbs:195-197;
// PackageFormat_generated.h:3521-3523 (IsAutoEnvClass::FlatBuffersVTableOffset).
const CHIRFB_IS_AUTO_ENV_CLASS_VT_VALUE: UInt16 = 4u16

// IsCapturedClassInCC table field slot offsets. PackageFormat.fbs:199-201;
// PackageFormat_generated.h:3562-3564 (IsCapturedClassInCC::FlatBuffersVTableOffset).
const CHIRFB_IS_CAPTURED_CLASS_IN_CC_VT_VALUE: UInt16 = 4u16

// EnumCaseIndex table field slot offsets. PackageFormat.fbs:203-205;
// PackageFormat_generated.h:3603-3605 (EnumCaseIndex::FlatBuffersVTableOffset).
const CHIRFB_ENUM_CASE_INDEX_VT_INDEX: UInt16 = 4u16
const CHIRFB_MATCH_CASE_ID_VT_ID: UInt16 = 4u16

// VirMethodOffset table field slot offsets. PackageFormat.fbs:207-209;
// PackageFormat_generated.h:3644-3646 (VirMethodOffset::FlatBuffersVTableOffset).
const CHIRFB_VIR_METHOD_OFFSET_VT_OFFSET: UInt16 = 4u16

// WrappedRawMethod table field slot offsets. PackageFormat.fbs:211-213;
// PackageFormat_generated.h:3685-3687 (WrappedRawMethod::FlatBuffersVTableOffset).
const CHIRFB_WRAPPED_RAW_METHOD_VT_RAWMETHOD: UInt16 = 4u16

// OverrideSrcFuncType table field slot offsets. PackageFormat.fbs:215-217;
// PackageFormat_generated.h:3726-3728 (OverrideSrcFuncType::FlatBuffersVTableOffset).
const CHIRFB_OVERRIDE_SRC_FUNC_TYPE_VT_TYPE: UInt16 = 4u16

// Base table field slot offsets. PackageFormat.fbs:235-239;
// PackageFormat_generated.h:3767-3772 (Base::FlatBuffersVTableOffset).
const CHIRFB_BASE_VT_ANNOS_TYPE: UInt16 = 4u16
const CHIRFB_BASE_VT_ANNOS: UInt16 = 6u16
const CHIRFB_BASE_VT_LOC: UInt16 = 8u16
const CHIRFB_BASE_VT_ATTRIBUTES: UInt16 = 10u16

// Value table field slot offsets. PackageFormat.fbs:251-256;
// PackageFormat_generated.h:3858-3863 (Value::FlatBuffersVTableOffset).
const CHIRFB_VALUE_VT_BASE: UInt16 = 4u16
const CHIRFB_VALUE_VT_TYPE: UInt16 = 6u16
const CHIRFB_VALUE_VT_IDENTIFIER: UInt16 = 8u16
const CHIRFB_VALUE_VT_KIND: UInt16 = 10u16

// LiteralValue table field slot offsets. PackageFormat.fbs:269-272;
// PackageFormat_generated.h:3946-3949 (LiteralValue::FlatBuffersVTableOffset).
const CHIRFB_LITERAL_VALUE_VT_BASE: UInt16 = 4u16
const CHIRFB_LITERAL_VALUE_VT_LITERALKIND: UInt16 = 6u16

// BoolLiteral table field slot offsets. PackageFormat.fbs:274-277;
// PackageFormat_generated.h:3998-4001 (BoolLiteral::FlatBuffersVTableOffset).
const CHIRFB_BOOL_LITERAL_VT_BASE: UInt16 = 4u16
const CHIRFB_BOOL_LITERAL_VT_VAL: UInt16 = 6u16

// StringLiteral table field slot offsets. PackageFormat.fbs:279-282;
// PackageFormat_generated.h:4050-4053 (StringLiteral::FlatBuffersVTableOffset).
const CHIRFB_STRING_LITERAL_VT_BASE: UInt16 = 4u16
const CHIRFB_STRING_LITERAL_VT_VAL: UInt16 = 6u16

// RuneLiteral table field slot offsets. PackageFormat.fbs:284-287;
// PackageFormat_generated.h:4114-4117 (RuneLiteral::FlatBuffersVTableOffset).
const CHIRFB_RUNE_LITERAL_VT_BASE: UInt16 = 4u16
const CHIRFB_RUNE_LITERAL_VT_VAL: UInt16 = 6u16

// IntLiteral table field slot offsets. PackageFormat.fbs:289-292;
// PackageFormat_generated.h:4166-4169 (IntLiteral::FlatBuffersVTableOffset).
const CHIRFB_INT_LITERAL_VT_BASE: UInt16 = 4u16
const CHIRFB_INT_LITERAL_VT_VAL: UInt16 = 6u16

// FloatLiteral table field slot offsets. PackageFormat.fbs:294-297;
// PackageFormat_generated.h:4218-4221 (FloatLiteral::FlatBuffersVTableOffset).
const CHIRFB_FLOAT_LITERAL_VT_BASE: UInt16 = 4u16
const CHIRFB_FLOAT_LITERAL_VT_VAL: UInt16 = 6u16

// UnitLiteral table field slot offsets. PackageFormat.fbs:299-301;
// PackageFormat_generated.h:4270-4272 (UnitLiteral::FlatBuffersVTableOffset).
const CHIRFB_UNIT_LITERAL_VT_BASE: UInt16 = 4u16

// NullLiteral table field slot offsets. PackageFormat.fbs:303-305;
// PackageFormat_generated.h:4312-4314 (NullLiteral::FlatBuffersVTableOffset).
const CHIRFB_NULL_LITERAL_VT_BASE: UInt16 = 4u16

// Parameter table field slot offsets. PackageFormat.fbs:307-313;
// PackageFormat_generated.h:4354-4360 (Parameter::FlatBuffersVTableOffset).
const CHIRFB_PARAMETER_VT_BASE: UInt16 = 4u16
const CHIRFB_PARAMETER_VT_OWNEDFUNC: UInt16 = 6u16
const CHIRFB_PARAMETER_VT_OWNEDLAMBDA: UInt16 = 8u16
const CHIRFB_PARAMETER_VT_SRCCODEIDENTIFIER: UInt16 = 10u16
const CHIRFB_PARAMETER_VT_ANNOINFO: UInt16 = 12u16
const CHIRFB_PARAMETER_VT_PARAMDFTVALFUNC: UInt16 = 14u16

// LocalVar table field slot offsets. PackageFormat.fbs:315-320;
// PackageFormat_generated.h:4455-4460 (LocalVar::FlatBuffersVTableOffset).
const CHIRFB_LOCAL_VAR_VT_BASE: UInt16 = 4u16
const CHIRFB_LOCAL_VAR_VT_ASSOCIATEDEXPR: UInt16 = 6u16
const CHIRFB_LOCAL_VAR_VT_ISRETVAL: UInt16 = 8u16
const CHIRFB_LOCAL_VAR_VT_SRCCODEIDENTIFIER: UInt16 = 10u16

// GlobalValue table field slot offsets. PackageFormat.fbs:322-330;
// PackageFormat_generated.h:4543-4551 (GlobalValue::FlatBuffersVTableOffset).
const CHIRFB_GLOBAL_VALUE_VT_BASE: UInt16 = 4u16
const CHIRFB_GLOBAL_VALUE_VT_SRCCODEIDENTIFIER: UInt16 = 6u16
const CHIRFB_GLOBAL_VALUE_VT_RAWMANGLEDNAME: UInt16 = 8u16
const CHIRFB_GLOBAL_VALUE_VT_PACKAGENAME: UInt16 = 10u16
const CHIRFB_GLOBAL_VALUE_VT_DECLAREDPARENT: UInt16 = 12u16
const CHIRFB_GLOBAL_VALUE_VT_FEATURES: UInt16 = 14u16
const CHIRFB_GLOBAL_VALUE_VT_ANNOINFO: UInt16 = 16u16

// GlobalVar table field slot offsets. PackageFormat.fbs:332-336;
// PackageFormat_generated.h:4675-4678 (GlobalVar::FlatBuffersVTableOffset).
const CHIRFB_GLOBAL_VAR_VT_BASE: UInt16 = 4u16
const CHIRFB_GLOBAL_VAR_VT_INITIALIZER: UInt16 = 6u16

// FuncSigInfo table field slot offsets. PackageFormat.fbs:356-360;
// PackageFormat_generated.h:4727-4731 (FuncSigInfo::FlatBuffersVTableOffset).
const CHIRFB_FUNC_SIG_INFO_VT_FUNCNAME: UInt16 = 4u16
const CHIRFB_FUNC_SIG_INFO_VT_FUNCTYPE: UInt16 = 6u16
const CHIRFB_FUNC_SIG_INFO_VT_GENERICTYPEPARAMS: UInt16 = 8u16

// Function table field slot offsets. PackageFormat.fbs:362-378;
// PackageFormat_generated.h:4804-4820 (Function::FlatBuffersVTableOffset).
const CHIRFB_FUNCTION_VT_BASE: UInt16 = 4u16
const CHIRFB_FUNCTION_VT_GENERICDECL: UInt16 = 6u16
const CHIRFB_FUNCTION_VT_FUNCKIND: UInt16 = 8u16
const CHIRFB_FUNCTION_VT_ISFASTNATIVE: UInt16 = 10u16
const CHIRFB_FUNCTION_VT_ISCFFIWRAPPER: UInt16 = 12u16
const CHIRFB_FUNCTION_VT_ORIGINALLAMBDAINFO: UInt16 = 14u16
const CHIRFB_FUNCTION_VT_GENERICTYPEPARAMS: UInt16 = 16u16
const CHIRFB_FUNCTION_VT_PARAMDFTVALHOSTPARAM: UInt16 = 18u16
const CHIRFB_FUNCTION_VT_BODY: UInt16 = 20u16
const CHIRFB_FUNCTION_VT_PARAMS: UInt16 = 22u16
const CHIRFB_FUNCTION_VT_RETVAL: UInt16 = 24u16
const CHIRFB_FUNCTION_VT_PROPLOC: UInt16 = 26u16
const CHIRFB_FUNCTION_VT_LOCALID: UInt16 = 28u16
const CHIRFB_FUNCTION_VT_BLOCKID: UInt16 = 30u16
const CHIRFB_FUNCTION_VT_BLOCKGROUPID: UInt16 = 32u16

// Block table field slot offsets. PackageFormat.fbs:380-387;
// PackageFormat_generated.h:5028-5035 (Block::FlatBuffersVTableOffset).
const CHIRFB_BLOCK_VT_BASE: UInt16 = 4u16
const CHIRFB_BLOCK_VT_PARENTGROUP: UInt16 = 6u16
const CHIRFB_BLOCK_VT_EXPRS: UInt16 = 8u16
const CHIRFB_BLOCK_VT_PREDECESSORS: UInt16 = 10u16
const CHIRFB_BLOCK_VT_ISLANDINGPADBLOCK: UInt16 = 12u16
const CHIRFB_BLOCK_VT_EXCEPTIONCATCHLIST: UInt16 = 14u16

// BlockGroup table field slot offsets. PackageFormat.fbs:389-395;
// PackageFormat_generated.h:5144-5150 (BlockGroup::FlatBuffersVTableOffset).
const CHIRFB_BLOCK_GROUP_VT_BASE: UInt16 = 4u16
const CHIRFB_BLOCK_GROUP_VT_ENTRYBLOCK: UInt16 = 6u16
const CHIRFB_BLOCK_GROUP_VT_BLOCKS: UInt16 = 8u16
const CHIRFB_BLOCK_GROUP_VT_OWNEDFUNC: UInt16 = 10u16
const CHIRFB_BLOCK_GROUP_VT_OWNEDEXPRESSION: UInt16 = 12u16

// CustomAnnoInstance table field slot offsets. PackageFormat.fbs:404-408;
// PackageFormat_generated.h:5244-5248 (CustomAnnoInstance::FlatBuffersVTableOffset).
const CHIRFB_CUSTOM_ANNO_INSTANCE_VT_ANNOCLASSNAME: UInt16 = 4u16
const CHIRFB_CUSTOM_ANNO_INSTANCE_VT_ARGVALUES: UInt16 = 6u16
const CHIRFB_CUSTOM_ANNO_INSTANCE_VT_LOC: UInt16 = 8u16

// AnnoInfo table field slot offsets. PackageFormat.fbs:410-413;
// PackageFormat_generated.h:5323-5326 (AnnoInfo::FlatBuffersVTableOffset).
const CHIRFB_ANNO_INFO_VT_MANGLEDNAME: UInt16 = 4u16
const CHIRFB_ANNO_INFO_VT_ANNOINSTANCES: UInt16 = 6u16

// MemberVarInfo table field slot offsets. PackageFormat.fbs:415-424;
// PackageFormat_generated.h:5389-5398 (MemberVarInfo::FlatBuffersVTableOffset).
const CHIRFB_MEMBER_VAR_INFO_VT_NAME: UInt16 = 4u16
const CHIRFB_MEMBER_VAR_INFO_VT_RAWMANGLEDNAME: UInt16 = 6u16
const CHIRFB_MEMBER_VAR_INFO_VT_TYPE: UInt16 = 8u16
const CHIRFB_MEMBER_VAR_INFO_VT_ATTRIBUTES: UInt16 = 10u16
const CHIRFB_MEMBER_VAR_INFO_VT_LOC: UInt16 = 12u16
const CHIRFB_MEMBER_VAR_INFO_VT_ANNOINFO: UInt16 = 14u16
const CHIRFB_MEMBER_VAR_INFO_VT_INITIALIZERFUNC: UInt16 = 16u16
const CHIRFB_MEMBER_VAR_INFO_VT_OUTERDEF: UInt16 = 18u16

// VirtualMethodInfo table field slot offsets. PackageFormat.fbs:426-437;
// PackageFormat_generated.h:5528-5537 (VirtualMethodInfo::FlatBuffersVTableOffset).
const CHIRFB_VIRTUAL_METHOD_INFO_VT_FUNCNAME: UInt16 = 4u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_SIGTYPE: UInt16 = 6u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_METHODGENERICTYPEPARAMS: UInt16 = 8u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_INSTANCE: UInt16 = 10u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_ATTRIBUTES: UInt16 = 12u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_ORIGINALTYPE: UInt16 = 14u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_PARENTTYPE: UInt16 = 16u16
const CHIRFB_VIRTUAL_METHOD_INFO_VT_RETURNTYPE: UInt16 = 18u16

// VTableInType table field slot offsets. PackageFormat.fbs:439-444;
// PackageFormat_generated.h:5665-5668 (VTableInType::FlatBuffersVTableOffset).
const CHIRFB_V_TABLE_IN_TYPE_VT_SRCPARENTTYPE: UInt16 = 4u16
const CHIRFB_V_TABLE_IN_TYPE_VT_VIRTUALMETHODS: UInt16 = 6u16

// CustomTypeDef table field slot offsets. PackageFormat.fbs:446-462;
// PackageFormat_generated.h:5729-5745 (CustomTypeDef::FlatBuffersVTableOffset).
const CHIRFB_CUSTOM_TYPE_DEF_VT_BASE: UInt16 = 4u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_KIND: UInt16 = 6u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_CUSTOMTYPEDEFID: UInt16 = 8u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_SRCCODEIDENTIFIER: UInt16 = 10u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_IDENTIFIER: UInt16 = 12u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_PACKAGENAME: UInt16 = 14u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_TYPE: UInt16 = 16u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_GENERICDECL: UInt16 = 18u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_METHODS: UInt16 = 20u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_IMPLEMENTEDINTERFACES: UInt16 = 22u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_INSTANCEMEMBERVARS: UInt16 = 24u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_STATICMEMBERVARS: UInt16 = 26u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_ANNOINFO: UInt16 = 28u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_VTABLE: UInt16 = 30u16
const CHIRFB_CUSTOM_TYPE_DEF_VT_INSTANCEVARINITFUNC: UInt16 = 32u16

// EnumCtorInfo table field slot offsets. PackageFormat.fbs:464-469;
// PackageFormat_generated.h:5966-5971 (EnumCtorInfo::FlatBuffersVTableOffset).
const CHIRFB_ENUM_CTOR_INFO_VT_SRCCODENAME: UInt16 = 4u16
const CHIRFB_ENUM_CTOR_INFO_VT_MANGLEDNAME: UInt16 = 6u16
const CHIRFB_ENUM_CTOR_INFO_VT_FUNCTYPE: UInt16 = 8u16
const CHIRFB_ENUM_CTOR_INFO_VT_ANNOINFO: UInt16 = 10u16

// EnumDef table field slot offsets. PackageFormat.fbs:471-475;
// PackageFormat_generated.h:6056-6060 (EnumDef::FlatBuffersVTableOffset).
const CHIRFB_ENUM_DEF_VT_BASE: UInt16 = 4u16
const CHIRFB_ENUM_DEF_VT_CTORS: UInt16 = 6u16
const CHIRFB_ENUM_DEF_VT_NONEXHAUSTIVE: UInt16 = 8u16

// StructDef table field slot offsets. PackageFormat.fbs:477-480;
// PackageFormat_generated.h:6133-6136 (StructDef::FlatBuffersVTableOffset).
const CHIRFB_STRUCT_DEF_VT_BASE: UInt16 = 4u16
const CHIRFB_STRUCT_DEF_VT_ISCSTRUCT: UInt16 = 6u16
const CHIRFB_STRUCT_DEF_VT_ALIGNMENT: UInt16 = 8u16
const CHIRFB_STRUCT_DEF_VT_ISPACKED: UInt16 = 10u16

// ExtendDef table field slot offsets. PackageFormat.fbs:482-486;
// PackageFormat_generated.h:6185-6189 (ExtendDef::FlatBuffersVTableOffset).
const CHIRFB_EXTEND_DEF_VT_BASE: UInt16 = 4u16
const CHIRFB_EXTEND_DEF_VT_EXTENDEDTYPE: UInt16 = 6u16
const CHIRFB_EXTEND_DEF_VT_GENERICPARAMS: UInt16 = 8u16

// ClassDef table field slot offsets. PackageFormat.fbs:488-494;
// PackageFormat_generated.h:6261-6267 (ClassDef::FlatBuffersVTableOffset).
const CHIRFB_CLASS_DEF_VT_BASE: UInt16 = 4u16
const CHIRFB_CLASS_DEF_VT_ISCLASS: UInt16 = 6u16
const CHIRFB_CLASS_DEF_VT_ISANNOTATION: UInt16 = 8u16
const CHIRFB_CLASS_DEF_VT_ANNOTATIONTARGETS: UInt16 = 10u16
const CHIRFB_CLASS_DEF_VT_SUPERCLASS: UInt16 = 12u16

// Expression table field slot offsets. PackageFormat.fbs:1030-1038;
// PackageFormat_generated.h:6361-6369 (Expression::FlatBuffersVTableOffset).
const CHIRFB_EXPRESSION_VT_BASE: UInt16 = 4u16
const CHIRFB_EXPRESSION_VT_KIND: UInt16 = 6u16
const CHIRFB_EXPRESSION_VT_OPERANDS: UInt16 = 8u16
const CHIRFB_EXPRESSION_VT_BLOCKGROUPS: UInt16 = 10u16
const CHIRFB_EXPRESSION_VT_OWNER: UInt16 = 12u16
const CHIRFB_EXPRESSION_VT_RESULTLOCALVAR: UInt16 = 14u16
const CHIRFB_EXPRESSION_VT_RESULTTY: UInt16 = 16u16

// UnaryExpressionBase table field slot offsets. PackageFormat.fbs:1040-1043;
// PackageFormat_generated.h:6487-6490 (UnaryExpressionBase::FlatBuffersVTableOffset).
const CHIRFB_UNARY_EXPRESSION_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_UNARY_EXPRESSION_BASE_VT_OVERFLOWSTRATEGY: UInt16 = 6u16

// BinaryExpressionBase table field slot offsets. PackageFormat.fbs:1045-1048;
// PackageFormat_generated.h:6539-6542 (BinaryExpressionBase::FlatBuffersVTableOffset).
const CHIRFB_BINARY_EXPRESSION_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_BINARY_EXPRESSION_BASE_VT_OVERFLOWSTRATEGY: UInt16 = 6u16

// AllocateBase table field slot offsets. PackageFormat.fbs:1050-1053;
// PackageFormat_generated.h:6591-6594 (AllocateBase::FlatBuffersVTableOffset).
const CHIRFB_ALLOCATE_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_ALLOCATE_BASE_VT_ALLOCATEDTYPE: UInt16 = 6u16

// FuncCall table field slot offsets. PackageFormat.fbs:1055-1059;
// PackageFormat_generated.h:6643-6647 (FuncCall::FlatBuffersVTableOffset).
const CHIRFB_FUNC_CALL_VT_BASE: UInt16 = 4u16
const CHIRFB_FUNC_CALL_VT_INSTANTIATEDTYPEARGS: UInt16 = 6u16
const CHIRFB_FUNC_CALL_VT_OBJTYPE: UInt16 = 8u16

// ApplyBase table field slot offsets. PackageFormat.fbs:1061-1064;
// PackageFormat_generated.h:6719-6722 (ApplyBase::FlatBuffersVTableOffset).
const CHIRFB_APPLY_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_APPLY_BASE_VT_ISSUPERCALL: UInt16 = 6u16

// InvokeBase table field slot offsets. PackageFormat.fbs:1066-1069;
// PackageFormat_generated.h:6771-6774 (InvokeBase::FlatBuffersVTableOffset).
const CHIRFB_INVOKE_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_INVOKE_BASE_VT_OVERFLOWSTRATEGY: UInt16 = 6u16

// IntrinsicBase table field slot offsets. PackageFormat.fbs:1071-1074;
// PackageFormat_generated.h:6824-6827 (IntrinsicBase::FlatBuffersVTableOffset).
const CHIRFB_INTRINSIC_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_INTRINSIC_BASE_VT_INTRINSICKIND: UInt16 = 6u16

// NumericCastBase table field slot offsets. PackageFormat.fbs:1076-1079;
// PackageFormat_generated.h:6876-6879 (NumericCastBase::FlatBuffersVTableOffset).
const CHIRFB_NUMERIC_CAST_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_NUMERIC_CAST_BASE_VT_OVERFLOWSTRATEGY: UInt16 = 6u16

// Branch table field slot offsets. PackageFormat.fbs:1081-1084;
// PackageFormat_generated.h:6928-6931 (Branch::FlatBuffersVTableOffset).
const CHIRFB_BRANCH_VT_BASE: UInt16 = 4u16
const CHIRFB_BRANCH_VT_SOURCEEXPR: UInt16 = 6u16

// MultiBranch table field slot offsets. PackageFormat.fbs:1086-1089;
// PackageFormat_generated.h:6980-6983 (MultiBranch::FlatBuffersVTableOffset).
const CHIRFB_MULTI_BRANCH_VT_BASE: UInt16 = 4u16
const CHIRFB_MULTI_BRANCH_VT_CASEVALUES: UInt16 = 6u16
const CHIRFB_MULTI_BRANCH_VT_SOURCEEXPR: UInt16 = 8u16

// GetElementRef table field slot offsets. PackageFormat.fbs:1091-1094;
// PackageFormat_generated.h:7044-7047 (GetElementRef::FlatBuffersVTableOffset).
const CHIRFB_GET_ELEMENT_REF_VT_BASE: UInt16 = 4u16
const CHIRFB_GET_ELEMENT_REF_VT_PATH: UInt16 = 6u16

// GetElementByName table field slot offsets. PackageFormat.fbs:1096-1099;
// PackageFormat_generated.h:7108-7111 (GetElementByName::FlatBuffersVTableOffset).
const CHIRFB_GET_ELEMENT_BY_NAME_VT_BASE: UInt16 = 4u16
const CHIRFB_GET_ELEMENT_BY_NAME_VT_FIELDNAMES: UInt16 = 6u16

// StoreElementRef table field slot offsets. PackageFormat.fbs:1101-1104;
// PackageFormat_generated.h:7173-7176 (StoreElementRef::FlatBuffersVTableOffset).
const CHIRFB_STORE_ELEMENT_REF_VT_BASE: UInt16 = 4u16
const CHIRFB_STORE_ELEMENT_REF_VT_PATH: UInt16 = 6u16

// StoreElementByName table field slot offsets. PackageFormat.fbs:1106-1109;
// PackageFormat_generated.h:7237-7240 (StoreElementByName::FlatBuffersVTableOffset).
const CHIRFB_STORE_ELEMENT_BY_NAME_VT_BASE: UInt16 = 4u16
const CHIRFB_STORE_ELEMENT_BY_NAME_VT_FIELDNAMES: UInt16 = 6u16

// InstanceOf table field slot offsets. PackageFormat.fbs:1111-1114;
// PackageFormat_generated.h:7302-7305 (InstanceOf::FlatBuffersVTableOffset).
const CHIRFB_INSTANCE_OF_VT_BASE: UInt16 = 4u16
const CHIRFB_INSTANCE_OF_VT_TARGETTYPE: UInt16 = 6u16

// Field table field slot offsets. PackageFormat.fbs:1116-1119;
// PackageFormat_generated.h:7354-7357 (Field::FlatBuffersVTableOffset).
const CHIRFB_FIELD_VT_BASE: UInt16 = 4u16
const CHIRFB_FIELD_VT_PATH: UInt16 = 6u16

// FieldByName table field slot offsets. PackageFormat.fbs:1121-1124;
// PackageFormat_generated.h:7418-7421 (FieldByName::FlatBuffersVTableOffset).
const CHIRFB_FIELD_BY_NAME_VT_BASE: UInt16 = 4u16
const CHIRFB_FIELD_BY_NAME_VT_FIELDNAMES: UInt16 = 6u16

// RawArrayAllocateBase table field slot offsets. PackageFormat.fbs:1126-1129;
// PackageFormat_generated.h:7483-7486 (RawArrayAllocateBase::FlatBuffersVTableOffset).
const CHIRFB_RAW_ARRAY_ALLOCATE_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_RAW_ARRAY_ALLOCATE_BASE_VT_ELEMENTTYPE: UInt16 = 6u16

// Debug table field slot offsets. PackageFormat.fbs:1131-1134;
// PackageFormat_generated.h:7535-7538 (Debug::FlatBuffersVTableOffset).
const CHIRFB_DEBUG_VT_BASE: UInt16 = 4u16
const CHIRFB_DEBUG_VT_SRCCODENAME: UInt16 = 6u16

// SpawnBase table field slot offsets. PackageFormat.fbs:1136-1139;
// PackageFormat_generated.h:7599-7602 (SpawnBase::FlatBuffersVTableOffset).
const CHIRFB_SPAWN_BASE_VT_BASE: UInt16 = 4u16
const CHIRFB_SPAWN_BASE_VT_EXECUTECLOSURE: UInt16 = 6u16

// Lambda table field slot offsets. PackageFormat.fbs:1141-1152;
// PackageFormat_generated.h:7651-7662 (Lambda::FlatBuffersVTableOffset).
const CHIRFB_LAMBDA_VT_BASE: UInt16 = 4u16
const CHIRFB_LAMBDA_VT_FUNCTY: UInt16 = 6u16
const CHIRFB_LAMBDA_VT_ISLOCALFUNC: UInt16 = 8u16
const CHIRFB_LAMBDA_VT_IDENTIFIER: UInt16 = 10u16
const CHIRFB_LAMBDA_VT_SRCCODENAME: UInt16 = 12u16
const CHIRFB_LAMBDA_VT_PARAMS: UInt16 = 14u16
const CHIRFB_LAMBDA_VT_GENERICTYPEPARAMS: UInt16 = 16u16
const CHIRFB_LAMBDA_VT_BODY: UInt16 = 18u16
const CHIRFB_LAMBDA_VT_RETVAL: UInt16 = 20u16
const CHIRFB_LAMBDA_VT_ISCOMPILETIMEVALUE: UInt16 = 22u16
const CHIRFB_LAMBDA_VT_PARAMDFTVALHOSTPARAM: UInt16 = 24u16
const CHIRFB_LAMBDA_VT_GENERICDECL: UInt16 = 26u16

// GetInstantiateValue table field slot offsets. PackageFormat.fbs:1154-1157;
// PackageFormat_generated.h:7817-7820 (GetInstantiateValue::FlatBuffersVTableOffset).
const CHIRFB_GET_INSTANTIATE_VALUE_VT_BASE: UInt16 = 4u16
const CHIRFB_GET_INSTANTIATE_VALUE_VT_INSTANTIATETYPES: UInt16 = 6u16

// GetRTTIStatic table field slot offsets. PackageFormat.fbs:1159-1162;
// PackageFormat_generated.h:7881-7884 (GetRTTIStatic::FlatBuffersVTableOffset).
const CHIRFB_GET_RTTI_STATIC_VT_BASE: UInt16 = 4u16
const CHIRFB_GET_RTTI_STATIC_VT_RTTITYPE: UInt16 = 6u16

// CHIRPackage table field slot offsets. PackageFormat.fbs:1236-1247;
// PackageFormat_generated.h:7933-7948 (CHIRPackage::FlatBuffersVTableOffset).
const CHIRFB_CHIR_PACKAGE_VT_NAME: UInt16 = 4u16
const CHIRFB_CHIR_PACKAGE_VT_PATH: UInt16 = 6u16
const CHIRFB_CHIR_PACKAGE_VT_PKGACCESSLEVEL: UInt16 = 8u16
const CHIRFB_CHIR_PACKAGE_VT_TYPES_TYPE: UInt16 = 10u16
const CHIRFB_CHIR_PACKAGE_VT_TYPES: UInt16 = 12u16
const CHIRFB_CHIR_PACKAGE_VT_VALUES_TYPE: UInt16 = 14u16
const CHIRFB_CHIR_PACKAGE_VT_VALUES: UInt16 = 16u16
const CHIRFB_CHIR_PACKAGE_VT_EXPRS_TYPE: UInt16 = 18u16
const CHIRFB_CHIR_PACKAGE_VT_EXPRS: UInt16 = 20u16
const CHIRFB_CHIR_PACKAGE_VT_DEFS_TYPE: UInt16 = 22u16
const CHIRFB_CHIR_PACKAGE_VT_DEFS: UInt16 = 24u16
const CHIRFB_CHIR_PACKAGE_VT_PACKAGEINITFUNC: UInt16 = 26u16
const CHIRFB_CHIR_PACKAGE_VT_PHASE: UInt16 = 28u16
const CHIRFB_CHIR_PACKAGE_VT_PACKAGELITERALINITFUNC: UInt16 = 30u16
