package cjcj::modules

import cjcj::ast.*
import cjcj::option.OptimizationLevel
import cjcj::utils.CJC_ABORT
import std.collection.ArrayList

func CjoVersionBytes(): ArrayList<UInt8> {
    let out = ArrayList<UInt8>(3)
    out.add(CJO_MAJOR_VERSION)
    out.add(CJO_MINOR_VERSION)
    out.add(CJO_PATCH_VERSION)
    return out
}

func DeclKindToFlat(decl: Decl): UInt16 {
    if (decl is ThisParam) { return 14u16 }
    if ((decl as ClassDecl).isSome()) { return 1u16 }
    if ((decl as InterfaceDecl).isSome()) { return 2u16 }
    if ((decl as FuncDecl).isSome()) { return 3u16 }
    if ((decl as PropDecl).isSome()) { return 4u16 }
    if ((decl as FuncParam).isSome()) { return 7u16 }
    if ((decl as GenericParamDecl).isSome()) { return 12u16 }
    if ((decl as VarDecl).isSome()) { return 5u16 }
    if ((decl as VarWithPatternDecl).isSome()) { return 6u16 }
    if ((decl as StructDecl).isSome()) { return 8u16 }
    if ((decl as EnumDecl).isSome()) { return 9u16 }
    if ((decl as ExtendDecl).isSome()) { return 10u16 }
    if ((decl as TypeAliasDecl).isSome()) { return 11u16 }
    if ((decl as BuiltInDecl).isSome()) { return 13u16 }
    return 0u16
}

func DeclInfoTypeToFlat(decl: Decl): UInt8 {
    if (decl is ThisParam) { return 0u8 }
    if ((decl as ClassDecl).isSome()) { return 1u8 }
    if ((decl as InterfaceDecl).isSome()) { return 2u8 }
    if ((decl as StructDecl).isSome()) { return 3u8 }
    if ((decl as EnumDecl).isSome()) { return 4u8 }
    if ((decl as ExtendDecl).isSome()) { return 5u8 }
    if ((decl as PropDecl).isSome()) { return 6u8 }
    if ((decl as FuncDecl).isSome()) { return 10u8 }
    if ((decl as FuncParam).isSome()) { return 9u8 }
    if ((decl as VarDecl).isSome()) { return 7u8 }
    if ((decl as VarWithPatternDecl).isSome()) { return 8u8 }
    if ((decl as BuiltInDecl).isSome()) { return 11u8 }
    if ((decl as TypeAliasDecl).isSome()) { return 12u8 }
    return 0u8
}

func BuiltInTypeToFlat(kind: BuiltInType): UInt8 {
    return match (kind) {
        case BuiltInType.ARRAY => 0u8
        case BuiltInType.VARRAY => 1u8
        case BuiltInType.POINTER => 2u8
        case BuiltInType.CSTRING => 3u8
        case BuiltInType.CFUNC => 4u8
    }
}

func TypeKindToFlat(kind: TypeKind): UInt16 {
    return match (kind) {
        case TypeKind.TYPE_UNIT => 1u16
        case TypeKind.TYPE_INT8 => 2u16
        case TypeKind.TYPE_INT16 => 3u16
        case TypeKind.TYPE_INT32 => 4u16
        case TypeKind.TYPE_INT64 => 5u16
        case TypeKind.TYPE_INT_NATIVE => 6u16
        case TypeKind.TYPE_UINT8 => 7u16
        case TypeKind.TYPE_UINT16 => 8u16
        case TypeKind.TYPE_UINT32 => 9u16
        case TypeKind.TYPE_UINT64 => 10u16
        case TypeKind.TYPE_UINT_NATIVE => 11u16
        case TypeKind.TYPE_FLOAT16 => 12u16
        case TypeKind.TYPE_FLOAT32 => 13u16
        case TypeKind.TYPE_FLOAT64 => 14u16
        case TypeKind.TYPE_RUNE => 15u16
        case TypeKind.TYPE_NOTHING => 16u16
        case TypeKind.TYPE_BOOLEAN => 17u16
        case TypeKind.TYPE_TUPLE => 18u16
        case TypeKind.TYPE_ENUM => 19u16
        case TypeKind.TYPE_FUNC => 20u16
        case TypeKind.TYPE_STRUCT => 21u16
        case TypeKind.TYPE_ARRAY => 22u16
        case TypeKind.TYPE_VARRAY => 23u16
        case TypeKind.TYPE_POINTER => 24u16
        case TypeKind.TYPE_CSTRING => 25u16
        case TypeKind.TYPE_CLASS => 26u16
        case TypeKind.TYPE_INTERFACE => 27u16
        case TypeKind.TYPE => 28u16
        case TypeKind.TYPE_GENERICS => 29u16
        // ASTWriterImpl.h:346-350 maps non-schema/internal type kinds, such as TYPE_ANY, to
        // PackageFormat::TypeKind_Invalid rather than inventing extra ModuleFormat.fbs kinds.
        case _ => 0u16
    }
}

func OverflowPolicyToFlat(strategy: OverflowStrategy): UInt8 {
    return match (strategy) {
        case OverflowStrategy.NA => 0u8
        case OverflowStrategy.CHECKED => 1u8
        case OverflowStrategy.WRAPPING => 2u8
        case OverflowStrategy.THROWING => 3u8
        case OverflowStrategy.SATURATING => 4u8
        case OverflowStrategy.OVERFLOW_STRATEGY_END => CJC_ABORT(); return 0u8
    }
}

// ModuleFormat.fbs enum LitConstKind (fbs:388-397): Integer=0,RuneByte=1,Float=2,Rune=3,
// String=4,JString=5,Bool=6,Unit=7. Mirrors ASTWriter.cpp LIT_CONST_KIND_MAP.
func LitConstKindToFlat(kind: LitConstKind): UInt8 {
    return match (kind) {
        case LitConstKind.INTEGER => 0u8
        case LitConstKind.RUNE_BYTE => 1u8
        case LitConstKind.FLOAT => 2u8
        case LitConstKind.RUNE => 3u8
        case LitConstKind.STRING => 4u8
        case LitConstKind.JSTRING => 5u8
        case LitConstKind.BOOL => 6u8
        case LitConstKind.UNIT => 7u8
        case LitConstKind.NONE => CJC_ABORT(); return 0u8
    }
}

// ModuleFormat.fbs enum StringKind (fbs:398-403): Normal=0,JString=1,MultiLine=2,MultiLineRaw=3.
func StringKindToFlat(kind: StringKind): UInt8 {
    return match (kind) {
        case StringKind.NORMAL => 0u8
        case StringKind.JSTRING => 1u8
        case StringKind.MULTILINE => 2u8
        case StringKind.MULTILINE_RAW => 3u8
    }
}

// Mirrors CALL_KIND_MAP from ASTWriter.cpp:72-76 via Mapping.h:115-124.
func CallKindToFlat(kind: CallKind): UInt8 {
    return match (kind) {
        case CallKind.CALL_INVALID => 0u8
        case CallKind.CALL_DECLARED_FUNCTION => 1u8
        case CallKind.CALL_OBJECT_CREATION => 2u8
        case CallKind.CALL_FUNCTION_PTR => 3u8
        case CallKind.CALL_STRUCT_CREATION => 4u8
        case CallKind.CALL_SUPER_FUNCTION => 5u8
        case CallKind.CALL_VARIADIC_FUNCTION => 6u8
        case CallKind.CALL_ANNOTATION => 7u8
        case CallKind.CALL_BUILTIN_FUNCTION => 8u8
        case CallKind.CALL_INTRINSIC_FUNCTION => 9u8
    }
}

func OperatorKindToFlat(kind: TokenKind): UInt8 {
    if (kind == TokenKind.ILLEGAL) { return 0u8 }
    if (kind == TokenKind.LSQUARE) { return 1u8 }
    if (kind == TokenKind.LPAREN) { return 2u8 }
    if (kind == TokenKind.NOT) { return 3u8 }
    if (kind == TokenKind.EXP) { return 4u8 }
    if (kind == TokenKind.MUL) { return 5u8 }
    if (kind == TokenKind.DIV) { return 6u8 }
    if (kind == TokenKind.MOD) { return 7u8 }
    if (kind == TokenKind.ADD) { return 8u8 }
    if (kind == TokenKind.SUB) { return 9u8 }
    if (kind == TokenKind.LSHIFT) { return 10u8 }
    if (kind == TokenKind.RSHIFT) { return 11u8 }
    if (kind == TokenKind.LT) { return 12u8 }
    if (kind == TokenKind.LE) { return 13u8 }
    if (kind == TokenKind.GT) { return 14u8 }
    if (kind == TokenKind.GE) { return 15u8 }
    if (kind == TokenKind.EQUAL) { return 16u8 }
    if (kind == TokenKind.NOTEQ) { return 17u8 }
    if (kind == TokenKind.BITAND) { return 18u8 }
    if (kind == TokenKind.BITXOR) { return 19u8 }
    if (kind == TokenKind.BITOR) { return 20u8 }
    if (kind == TokenKind.INCR) { return 21u8 }
    if (kind == TokenKind.DECR) { return 22u8 }
    if (kind == TokenKind.IS) { return 23u8 }
    if (kind == TokenKind.AS) { return 24u8 }
    if (kind == TokenKind.AND) { return 25u8 }
    if (kind == TokenKind.OR) { return 26u8 }
    if (kind == TokenKind.COALESCING) { return 27u8 }
    if (kind == TokenKind.PIPELINE) { return 28u8 }
    if (kind == TokenKind.COMPOSITION) { return 29u8 }
    if (kind == TokenKind.ASSIGN) { return 30u8 }
    if (kind == TokenKind.EXP_ASSIGN) { return 31u8 }
    if (kind == TokenKind.MUL_ASSIGN) { return 32u8 }
    if (kind == TokenKind.DIV_ASSIGN) { return 33u8 }
    if (kind == TokenKind.MOD_ASSIGN) { return 34u8 }
    if (kind == TokenKind.ADD_ASSIGN) { return 35u8 }
    if (kind == TokenKind.SUB_ASSIGN) { return 36u8 }
    if (kind == TokenKind.LSHIFT_ASSIGN) { return 37u8 }
    if (kind == TokenKind.RSHIFT_ASSIGN) { return 38u8 }
    if (kind == TokenKind.BITAND_ASSIGN) { return 39u8 }
    if (kind == TokenKind.BITXOR_ASSIGN) { return 40u8 }
    if (kind == TokenKind.BITOR_ASSIGN) { return 41u8 }
    if (kind == TokenKind.AND_ASSIGN) { return 42u8 }
    if (kind == TokenKind.OR_ASSIGN) { return 43u8 }
    throw IllegalArgumentException("not yet serialized in faithful .cjo writer: operator " + TokenKindLiteral(kind))
}

func CaptureKindToFlat(kind: CaptureKind): UInt8 {
    return match (kind) {
        case CaptureKind.NO_CAPTURE => 0u8
        case CaptureKind.CAPTURE_VAR => 1u8
        case CaptureKind.TRANSITIVE_CAPTURE => 2u8
    }
}

func ImportAccessModifier(importSpec: ImportSpec): UInt8 {
    if (let Some(modifier) <- importSpec.modifier) {
        if (modifier.modifier == TokenKind.INTERNAL) { return 1u8 }
        if (modifier.modifier == TokenKind.PROTECTED) { return 2u8 }
        if (modifier.modifier == TokenKind.PUBLIC) { return 3u8 }
    }
    return 0u8
}

func PackageAccess(access: AccessLevel): UInt8 {
    return match (access) {
        case AccessLevel.PUBLIC => 0u8
        case AccessLevel.PROTECTED => 1u8
        case AccessLevel.INTERNAL => 2u8
        case AccessLevel.PRIVATE => 2u8
    }
}

func OptimizationLevelToFlat(level: OptimizationLevel): UInt8 {
    return match (level) {
        case OptimizationLevel.O0 => 0u8
        case OptimizationLevel.O1 => 1u8
        case OptimizationLevel.O2 => 2u8
        case OptimizationLevel.O3 => 3u8
        case OptimizationLevel.Os => 4u8
        case OptimizationLevel.Oz => 5u8
    }
}
