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
    match (decl) {
        case _: ThisParam => 14u16
        case _: ClassDecl => 1u16
        case _: InterfaceDecl => 2u16
        case _: FuncDecl => 3u16
        case _: PropDecl => 4u16
        case _: FuncParam => 7u16
        case _: GenericParamDecl => 12u16
        case _: VarDecl => 5u16
        case _: VarWithPatternDecl => 6u16
        case _: StructDecl => 8u16
        case _: EnumDecl => 9u16
        case _: ExtendDecl => 10u16
        case _: TypeAliasDecl => 11u16
        case _: BuiltInDecl => 13u16
        case _ => 0u16
    }
}

func DeclInfoTypeToFlat(decl: Decl): UInt8 {
    match (decl) {
        case _: ThisParam => 0u8
        case _: ClassDecl => 1u8
        case _: InterfaceDecl => 2u8
        case _: StructDecl => 3u8
        case _: EnumDecl => 4u8
        case _: ExtendDecl => 5u8
        case _: PropDecl => 6u8
        case _: FuncDecl => 10u8
        case _: FuncParam => 9u8
        case _: VarDecl => 7u8
        case _: VarWithPatternDecl => 8u8
        case _: BuiltInDecl => 11u8
        case _: TypeAliasDecl => 12u8
        case _ => 0u8
    }
}

func BuiltInTypeToFlat(kind: BuiltInType): UInt8 {
    match (kind) {
        case BuiltInType.ARRAY => 0u8
        case BuiltInType.VARRAY => 1u8
        case BuiltInType.POINTER => 2u8
        case BuiltInType.CSTRING => 3u8
        case BuiltInType.CFUNC => 4u8
    }
}

func TypeKindToFlat(kind: TypeKind): UInt16 {
    match (kind) {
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
    match (strategy) {
        case OverflowStrategy.NA => 0u8
        case OverflowStrategy.CHECKED => 1u8
        case OverflowStrategy.WRAPPING => 2u8
        case OverflowStrategy.THROWING => 3u8
        case OverflowStrategy.SATURATING => 4u8
        case OverflowStrategy.OVERFLOW_STRATEGY_END =>
            CJC_ABORT()
            0u8
    }
}

// ModuleFormat.fbs enum LitConstKind (fbs:388-397): Integer=0,RuneByte=1,Float=2,Rune=3,
// String=4,JString=5,Bool=6,Unit=7. Mirrors ASTWriter.cpp LIT_CONST_KIND_MAP.
func LitConstKindToFlat(kind: LitConstKind): UInt8 {
    match (kind) {
        case LitConstKind.INTEGER => 0u8
        case LitConstKind.RUNE_BYTE => 1u8
        case LitConstKind.FLOAT => 2u8
        case LitConstKind.RUNE => 3u8
        case LitConstKind.STRING => 4u8
        case LitConstKind.JSTRING => 5u8
        case LitConstKind.BOOL => 6u8
        case LitConstKind.UNIT => 7u8
        case LitConstKind.NONE =>
            CJC_ABORT()
            0u8
    }
}

// ModuleFormat.fbs enum StringKind (fbs:398-403): Normal=0,JString=1,MultiLine=2,MultiLineRaw=3.
func StringKindToFlat(kind: StringKind): UInt8 {
    match (kind) {
        case StringKind.NORMAL => 0u8
        case StringKind.JSTRING => 1u8
        case StringKind.MULTILINE => 2u8
        case StringKind.MULTILINE_RAW => 3u8
    }
}

// Mirrors CALL_KIND_MAP from ASTWriter.cpp:72-76 via Mapping.h:115-124.
func CallKindToFlat(kind: CallKind): UInt8 {
    match (kind) {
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
    match (kind) {
        case TokenKind.ILLEGAL => 0u8
        case TokenKind.LSQUARE => 1u8
        case TokenKind.LPAREN => 2u8
        case TokenKind.NOT => 3u8
        case TokenKind.EXP => 4u8
        case TokenKind.MUL => 5u8
        case TokenKind.DIV => 6u8
        case TokenKind.MOD => 7u8
        case TokenKind.ADD => 8u8
        case TokenKind.SUB => 9u8
        case TokenKind.LSHIFT => 10u8
        case TokenKind.RSHIFT => 11u8
        case TokenKind.LT => 12u8
        case TokenKind.LE => 13u8
        case TokenKind.GT => 14u8
        case TokenKind.GE => 15u8
        case TokenKind.EQUAL => 16u8
        case TokenKind.NOTEQ => 17u8
        case TokenKind.BITAND => 18u8
        case TokenKind.BITXOR => 19u8
        case TokenKind.BITOR => 20u8
        case TokenKind.INCR => 21u8
        case TokenKind.DECR => 22u8
        case TokenKind.IS => 23u8
        case TokenKind.AS => 24u8
        case TokenKind.AND => 25u8
        case TokenKind.OR => 26u8
        case TokenKind.COALESCING => 27u8
        case TokenKind.PIPELINE => 28u8
        case TokenKind.COMPOSITION => 29u8
        case TokenKind.ASSIGN => 30u8
        case TokenKind.EXP_ASSIGN => 31u8
        case TokenKind.MUL_ASSIGN => 32u8
        case TokenKind.DIV_ASSIGN => 33u8
        case TokenKind.MOD_ASSIGN => 34u8
        case TokenKind.ADD_ASSIGN => 35u8
        case TokenKind.SUB_ASSIGN => 36u8
        case TokenKind.LSHIFT_ASSIGN => 37u8
        case TokenKind.RSHIFT_ASSIGN => 38u8
        case TokenKind.BITAND_ASSIGN => 39u8
        case TokenKind.BITXOR_ASSIGN => 40u8
        case TokenKind.BITOR_ASSIGN => 41u8
        case TokenKind.AND_ASSIGN => 42u8
        case TokenKind.OR_ASSIGN => 43u8
        case _ => throw IllegalArgumentException("not yet serialized in faithful .cjo writer: operator " + TokenKindLiteral(kind))
    }
}

func CaptureKindToFlat(kind: CaptureKind): UInt8 {
    match (kind) {
        case CaptureKind.NO_CAPTURE => 0u8
        case CaptureKind.CAPTURE_VAR => 1u8
        case CaptureKind.TRANSITIVE_CAPTURE => 2u8
    }
}

func ImportAccessModifier(importSpec: ImportSpec): UInt8 {
    let modifier = importSpec.modifier ?? return 0u8
    match (modifier.modifier) {
        case TokenKind.INTERNAL => 1u8
        case TokenKind.PROTECTED => 2u8
        case TokenKind.PUBLIC => 3u8
        case _ => 0u8
    }
}

func PackageAccess(access: AccessLevel): UInt8 {
    match (access) {
        case AccessLevel.PUBLIC => 0u8
        case AccessLevel.PROTECTED => 1u8
        case AccessLevel.INTERNAL => 2u8
        case AccessLevel.PRIVATE => 2u8
    }
}

func OptimizationLevelToFlat(level: OptimizationLevel): UInt8 {
    match (level) {
        case OptimizationLevel.O0 => 0u8
        case OptimizationLevel.O1 => 1u8
        case OptimizationLevel.O2 => 2u8
        case OptimizationLevel.O3 => 3u8
        case OptimizationLevel.Os => 4u8
        case OptimizationLevel.Oz => 5u8
    }
}
