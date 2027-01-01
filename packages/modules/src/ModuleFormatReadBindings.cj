package cjcj::modules

import cjcj::ast.CjoExportHashes
import cjcj::flatbuffers.{FlatBufferString, Offset, ReadScalar, Table, Vector, VerifierTemplate}

// FlatBuffers read/verify bindings for the 58 tables of ModuleFormat.fbs.
// The available accessors and verifiers mirror the corresponding structs in
// ModuleFormat_generated.h. Struct fields use the readers in
// ModuleFormatStructs.cj (size/align cited per struct: Position 20/4,
// DeclHash 40/8). Vectors of offsets (tables/strings) surface as
// Vector<Offset<Any>>; vectors of scalars as Vector<scalar>.

// ModuleFormat_generated.h:1983-2056 (FullId).
public class PackageFormat_FullId <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetPkgId(): Int32 { return GetField(MF_FULL_ID_VT_PKGID, 0i32) }
    public func GetDecl(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_FULL_ID_VT_DECL)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetIndex(): UInt32 { return GetField(MF_FULL_ID_VT_INDEX, 0u32) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Int32>(verifier, MF_FULL_ID_VT_PKGID, 4) &&
            VerifyOffset(verifier, MF_FULL_ID_VT_DECL) &&
            verifier.VerifyString(GetPointer(MF_FULL_ID_VT_DECL)) &&
            VerifyField<UInt32>(verifier, MF_FULL_ID_VT_INDEX, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2058-2092 (Constraint).
public class PackageFormat_Constraint <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetBegin(): Option<PackageFormat_Position> {
        return if (let Some(p) <- GetStruct(MF_CONSTRAINT_VT_BEGIN)) { Some(PackageFormat_Position(data, p)) } else { None }
    }
    public func GetEnd(): Option<PackageFormat_Position> {
        return if (let Some(p) <- GetStruct(MF_CONSTRAINT_VT_END)) { Some(PackageFormat_Position(data, p)) } else { None }
    }
    public func GetType(): UInt32 { return GetField(MF_CONSTRAINT_VT_TYPE, 0u32) }
    public func GetUppers(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_CONSTRAINT_VT_UPPERS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetIsImplicitlyIntroduced(): Bool { return GetField(MF_CONSTRAINT_VT_ISIMPLICITLYINTRODUCED, false) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyStructField(verifier, MF_CONSTRAINT_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_CONSTRAINT_VT_END, 20, 4) &&
            VerifyField<UInt32>(verifier, MF_CONSTRAINT_VT_TYPE, 4) &&
            VerifyOffset(verifier, MF_CONSTRAINT_VT_UPPERS) &&
            verifier.VerifyVector(GetPointer(MF_CONSTRAINT_VT_UPPERS), 4) &&
            VerifyField<Bool>(verifier, MF_CONSTRAINT_VT_ISIMPLICITLYINTRODUCED, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2157-2178 (Generic).
public class PackageFormat_Generic <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetTypeParameters(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_GENERIC_VT_TYPEPARAMETERS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetConstraints(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_GENERIC_VT_CONSTRAINTS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_GENERIC_VT_TYPEPARAMETERS) &&
            verifier.VerifyVector(GetPointer(MF_GENERIC_VT_TYPEPARAMETERS), 4) &&
            VerifyOffset(verifier, MF_GENERIC_VT_CONSTRAINTS) &&
            verifier.VerifyVector(GetPointer(MF_GENERIC_VT_CONSTRAINTS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_GENERIC_VT_CONSTRAINTS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Constraint(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2223-2244 (FuncParamList).
public class PackageFormat_FuncParamList <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetParams(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_FUNC_PARAM_LIST_VT_PARAMS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetDesugars(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_FUNC_PARAM_LIST_VT_DESUGARS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FUNC_PARAM_LIST_VT_PARAMS) &&
            verifier.VerifyVector(GetPointer(MF_FUNC_PARAM_LIST_VT_PARAMS), 4) &&
            VerifyOffset(verifier, MF_FUNC_PARAM_LIST_VT_DESUGARS) &&
            verifier.VerifyVector(GetPointer(MF_FUNC_PARAM_LIST_VT_DESUGARS), 4) &&
            VerifyField<UInt32>(verifier, 8, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2288-2320 (FuncBody).
public class PackageFormat_FuncBody <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    public func GetBodyIndex(): UInt32 { return GetField(MF_FUNC_BODY_VT_BODY, 0u32) }

    public func GetParamLists(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_FUNC_BODY_VT_PARAMLISTS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetRetType(): UInt32 { return GetField(MF_FUNC_BODY_VT_RETTYPE, 0u32) }
    public func GetRetMode(): UInt8 {
        let p = GetPointer(MF_FUNC_BODY_VT_RETTYMODE) ?? return 0u8
        return PackageFormat_Mode(data, p).Local()
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FUNC_BODY_VT_PARAMLISTS) &&
            verifier.VerifyVector(GetPointer(MF_FUNC_BODY_VT_PARAMLISTS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_FUNC_BODY_VT_PARAMLISTS),
                {p: Int64, v: VerifierTemplate => PackageFormat_FuncParamList(data, p).Verify(v)}) &&
            VerifyField<UInt32>(verifier, MF_FUNC_BODY_VT_RETTYPE, 4) &&
            VerifyField<UInt32>(verifier, MF_FUNC_BODY_VT_BODY, 4) &&
            VerifyField<Bool>(verifier, MF_FUNC_BODY_VT_ALWAYS, 1) &&
            VerifyField<UInt8>(verifier, MF_FUNC_BODY_VT_CAPTUREKIND, 1) &&
            VerifyOffset(verifier, 14) &&
            verifier.VerifyTable(GetPointer(14),
                { p: Int64, v: VerifierTemplate => PackageFormat_Mode(data, p).Verify(v) }) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2388-2409 (ArrayValue). val is [ConstValue].
class PackageFormat_ArrayValue <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_ARRAY_VALUE_VT_VAL_TYPE) &&
            verifier.VerifyVector(GetPointer(MF_ARRAY_VALUE_VT_VAL_TYPE), 1) &&
            VerifyOffset(verifier, MF_ARRAY_VALUE_VT_VAL) &&
            verifier.VerifyVector(GetPointer(MF_ARRAY_VALUE_VT_VAL), 4) &&
            VerifyConstValueVector(data, verifier, GetPointer(MF_ARRAY_VALUE_VT_VAL), GetPointer(MF_ARRAY_VALUE_VT_VAL_TYPE)) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2454-2524 (MemberValue). value is ConstValue union.
class PackageFormat_MemberValue <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func GetValueType(): UInt8 { return GetField(MF_MEMBER_VALUE_VT_VALUE_TYPE, 0u8) }
    func GetValue(): Option<Int64> { return GetPointer(MF_MEMBER_VALUE_VT_VALUE) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_MEMBER_VALUE_VT_FIELD) &&
            verifier.VerifyString(GetPointer(MF_MEMBER_VALUE_VT_FIELD)) &&
            VerifyField<UInt32>(verifier, MF_MEMBER_VALUE_VT_TYPE, 4) &&
            VerifyField<UInt8>(verifier, MF_MEMBER_VALUE_VT_VALUE_TYPE, 1) &&
            VerifyOffset(verifier, MF_MEMBER_VALUE_VT_VALUE) &&
            VerifyConstValue(data, verifier, GetValue(), GetValueType()) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2634-2662 (CompositeValue).
class PackageFormat_CompositeValue <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt32>(verifier, MF_COMPOSITE_VALUE_VT_TYPE, 4) &&
            VerifyOffset(verifier, MF_COMPOSITE_VALUE_VT_FIELDS) &&
            verifier.VerifyVector(GetPointer(MF_COMPOSITE_VALUE_VT_FIELDS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_COMPOSITE_VALUE_VT_FIELDS),
                {p: Int64, v: VerifierTemplate => PackageFormat_MemberValue(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2698-2739 (AutoDiffInfo).
class PackageFormat_AutoDiffInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_AUTO_DIFF_INFO_VT_ISDIFF, 1) &&
            VerifyField<Bool>(verifier, MF_AUTO_DIFF_INFO_VT_ISADJ, 1) &&
            VerifyOffset(verifier, MF_AUTO_DIFF_INFO_VT_PRIMAL) &&
            verifier.VerifyString(GetPointer(MF_AUTO_DIFF_INFO_VT_PRIMAL)) &&
            VerifyOffset(verifier, MF_AUTO_DIFF_INFO_VT_EXCEPTS) &&
            verifier.VerifyVector(GetPointer(MF_AUTO_DIFF_INFO_VT_EXCEPTS), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_AUTO_DIFF_INFO_VT_EXCEPTS)) &&
            VerifyOffset(verifier, MF_AUTO_DIFF_INFO_VT_INCLUDES) &&
            verifier.VerifyVector(GetPointer(MF_AUTO_DIFF_INFO_VT_INCLUDES), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_AUTO_DIFF_INFO_VT_INCLUDES)) &&
            VerifyField<UInt64>(verifier, MF_AUTO_DIFF_INFO_VT_STAGE, 8) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2815-2860 (ClassInfo).
public class PackageFormat_ClassInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInheritedTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_CLASS_INFO_VT_INHERITEDTYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetBody(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_CLASS_INFO_VT_BODY)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetAnnoTargets(): UInt8 { return GetField(MF_CLASS_INFO_VT_ANNOTARGETS, 0u8) }
    public func GetAnnoTargets2(): UInt8 { return GetField(MF_CLASS_INFO_VT_ANNOTARGETS2, 0u8) }
    public func GetRuntimeVisible(): Bool { return GetField(MF_CLASS_INFO_VT_RUNTIMEVISIBLE, false) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_CLASS_INFO_VT_INHERITEDTYPES) &&
            verifier.VerifyVector(GetPointer(MF_CLASS_INFO_VT_INHERITEDTYPES), 4) &&
            VerifyOffset(verifier, MF_CLASS_INFO_VT_BODY) &&
            verifier.VerifyVector(GetPointer(MF_CLASS_INFO_VT_BODY), 4) &&
            VerifyOffset(verifier, MF_CLASS_INFO_VT_ADINFO) &&
            verifier.VerifyTable(GetPointer(MF_CLASS_INFO_VT_ADINFO),
                {p: Int64, v: VerifierTemplate => PackageFormat_AutoDiffInfo(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_CLASS_INFO_VT_ISANNO, 1) &&
            VerifyField<UInt8>(verifier, MF_CLASS_INFO_VT_ANNOTARGETS, 1) &&
            VerifyField<Bool>(verifier, MF_CLASS_INFO_VT_RUNTIMEVISIBLE, 1) &&
            VerifyField<UInt8>(verifier, MF_CLASS_INFO_VT_ANNOTARGETS2, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:2941-2985 (InterfaceInfo).
public class PackageFormat_InterfaceInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInheritedTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_INTERFACE_INFO_VT_INHERITEDTYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetBody(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_INTERFACE_INFO_VT_BODY)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_INTERFACE_INFO_VT_INHERITEDTYPES) &&
            verifier.VerifyVector(GetPointer(MF_INTERFACE_INFO_VT_INHERITEDTYPES), 4) &&
            VerifyOffset(verifier, MF_INTERFACE_INFO_VT_BODY) &&
            verifier.VerifyVector(GetPointer(MF_INTERFACE_INFO_VT_BODY), 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3006-3050 (StructInfo).
public class PackageFormat_StructInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInheritedTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_STRUCT_INFO_VT_INHERITEDTYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetBody(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_STRUCT_INFO_VT_BODY)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_STRUCT_INFO_VT_INHERITEDTYPES) &&
            verifier.VerifyVector(GetPointer(MF_STRUCT_INFO_VT_INHERITEDTYPES), 4) &&
            VerifyOffset(verifier, MF_STRUCT_INFO_VT_BODY) &&
            verifier.VerifyVector(GetPointer(MF_STRUCT_INFO_VT_BODY), 4) &&
            VerifyOffset(verifier, MF_STRUCT_INFO_VT_ADINFO) &&
            verifier.VerifyTable(GetPointer(MF_STRUCT_INFO_VT_ADINFO),
                {p: Int64, v: VerifierTemplate => PackageFormat_AutoDiffInfo(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3084-3128 (EnumInfo).
public class PackageFormat_EnumInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInheritedTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_ENUM_INFO_VT_INHERITEDTYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetBody(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_ENUM_INFO_VT_BODY)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_ENUM_INFO_VT_INHERITEDTYPES) &&
            verifier.VerifyVector(GetPointer(MF_ENUM_INFO_VT_INHERITEDTYPES), 4) &&
            VerifyOffset(verifier, MF_ENUM_INFO_VT_BODY) &&
            verifier.VerifyVector(GetPointer(MF_ENUM_INFO_VT_BODY), 4) &&
            VerifyOffset(verifier, MF_ENUM_INFO_VT_ADINFO) &&
            verifier.VerifyTable(GetPointer(MF_ENUM_INFO_VT_ADINFO),
                {p: Int64, v: VerifierTemplate => PackageFormat_AutoDiffInfo(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_ENUM_INFO_VT_HASARGUMENTS, 1) &&
            VerifyField<Bool>(verifier, MF_ENUM_INFO_VT_NONEXHAUSTIVE, 1) &&
            VerifyStructField(verifier, MF_ENUM_INFO_VT_ELLIPSISPOS, 20, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3198-3242 (ExtendInfo).
public class PackageFormat_ExtendInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInheritedTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_EXTEND_INFO_VT_INHERITEDTYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetBody(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_EXTEND_INFO_VT_BODY)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_EXTEND_INFO_VT_INHERITEDTYPES) &&
            verifier.VerifyVector(GetPointer(MF_EXTEND_INFO_VT_INHERITEDTYPES), 4) &&
            VerifyOffset(verifier, MF_EXTEND_INFO_VT_BODY) &&
            verifier.VerifyVector(GetPointer(MF_EXTEND_INFO_VT_BODY), 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3263-3308 (VarInfo). value is ConstValue union.
public class PackageFormat_VarInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInitializer(): UInt32 { return GetField(MF_VAR_INFO_VT_INITIALIZER, 0u32) }
    func GetValueType(): UInt8 { return GetField(MF_VAR_INFO_VT_VALUE_TYPE, 0u8) }
    func GetValue(): Option<Int64> { return GetPointer(MF_VAR_INFO_VT_VALUE) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_VAR_INFO_VT_ISVAR, 1) &&
            VerifyField<Bool>(verifier, MF_VAR_INFO_VT_ISCONST, 1) &&
            VerifyField<Bool>(verifier, MF_VAR_INFO_VT_ISMEMBERPARAM, 1) &&
            VerifyField<UInt32>(verifier, MF_VAR_INFO_VT_INITIALIZER, 4) &&
            VerifyField<UInt8>(verifier, MF_VAR_INFO_VT_VALUE_TYPE, 1) &&
            VerifyOffset(verifier, MF_VAR_INFO_VT_VALUE) &&
            VerifyConstValue(data, verifier, GetValue(), GetValueType()) &&
            VerifyField<Bool>(verifier, 16, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3447-3491 (VarWithPatternInfo).
public class PackageFormat_VarWithPatternInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetIrrefutablePattern(): Option<PackageFormat_Pattern> {
        return if (let Some(p) <- GetPointer(MF_VAR_WITH_PATTERN_INFO_VT_IRREFUTABLEPATTERN)) { Some(PackageFormat_Pattern(data, p)) } else { None }
    }
    public func GetInitializer(): UInt32 { return GetField(MF_VAR_WITH_PATTERN_INFO_VT_INITIALIZER, 0u32) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_VAR_WITH_PATTERN_INFO_VT_ISVAR, 1) &&
            VerifyField<Bool>(verifier, MF_VAR_WITH_PATTERN_INFO_VT_ISCONST, 1) &&
            VerifyOffset(verifier, MF_VAR_WITH_PATTERN_INFO_VT_IRREFUTABLEPATTERN) &&
            verifier.VerifyTable(GetPointer(MF_VAR_WITH_PATTERN_INFO_VT_IRREFUTABLEPATTERN),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            VerifyField<UInt32>(verifier, MF_VAR_WITH_PATTERN_INFO_VT_INITIALIZER, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3519-3563 (FuncInfo).
public class PackageFormat_FuncInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetFuncBody(): Option<PackageFormat_FuncBody> {
        return if (let Some(p) <- GetPointer(MF_FUNC_INFO_VT_FUNCBODY)) { Some(PackageFormat_FuncBody(data, p)) } else { None }
    }
    public func GetIsInline(): Bool { return GetField(MF_FUNC_INFO_VT_ISINLINE, false) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FUNC_INFO_VT_FUNCBODY) &&
            verifier.VerifyTable(GetPointer(MF_FUNC_INFO_VT_FUNCBODY),
                {p: Int64, v: VerifierTemplate => PackageFormat_FuncBody(data, p).Verify(v)}) &&
            VerifyField<UInt8>(verifier, MF_FUNC_INFO_VT_OVERFLOWPOLICY, 1) &&
            VerifyField<UInt8>(verifier, MF_FUNC_INFO_VT_OP, 1) &&
            VerifyOffset(verifier, MF_FUNC_INFO_VT_ADINFO) &&
            verifier.VerifyTable(GetPointer(MF_FUNC_INFO_VT_ADINFO),
                {p: Int64, v: VerifierTemplate => PackageFormat_AutoDiffInfo(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_FUNC_INFO_VT_ISCONST, 1) &&
            VerifyField<Bool>(verifier, MF_FUNC_INFO_VT_ISINLINE, 1) &&
            VerifyField<Bool>(verifier, MF_FUNC_INFO_VT_ISFASTNATIVE, 1) &&
            VerifyField<Bool>(verifier, 18, 1) &&
            VerifyField<UInt8>(verifier, 20, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3622-3666 (ParamInfo).
public class PackageFormat_ParamInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetDefaultVal(): UInt32 { return GetField(MF_PARAM_INFO_VT_DEFAULTVAL, 0u32) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_PARAM_INFO_VT_ISNAMEDPARAM, 1) &&
            VerifyField<Bool>(verifier, MF_PARAM_INFO_VT_ISMEMBERPARAM, 1) &&
            VerifyField<UInt32>(verifier, MF_PARAM_INFO_VT_DEFAULTVAL, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3683-3727 (PropInfo).
public class PackageFormat_PropInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetSetters(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_PROP_INFO_VT_SETTERS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetGetters(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_PROP_INFO_VT_GETTERS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_PROP_INFO_VT_ISCONST, 1) &&
            VerifyField<Bool>(verifier, MF_PROP_INFO_VT_ISMUTABLE, 1) &&
            VerifyOffset(verifier, MF_PROP_INFO_VT_SETTERS) &&
            verifier.VerifyVector(GetPointer(MF_PROP_INFO_VT_SETTERS), 4) &&
            VerifyOffset(verifier, MF_PROP_INFO_VT_GETTERS) &&
            verifier.VerifyVector(GetPointer(MF_PROP_INFO_VT_GETTERS), 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3772-3812 (BuiltInInfo).
class PackageFormat_BuiltInInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt8>(verifier, MF_BUILT_IN_INFO_VT_BUILTINTYPE, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:3813-3853 (AliasInfo).
public class PackageFormat_AliasInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetAliasedTy(): UInt32 { return GetField(MF_ALIAS_INFO_VT_ALIASEDTY, 0u32) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt32>(verifier, MF_ALIAS_INFO_VT_ALIASEDTY, 4) &&
            verifier.EndTable()
    }
}

private class PluginSymbolMetaTable <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func verify(v: VerifierTemplate): Bool {
        VerifyTableStart(v) && VerifyOffset(v, 4) && v.VerifyString(GetPointer(4)) &&
            VerifyOffset(v, 6) && v.VerifyString(GetPointer(6)) && v.EndTable()
    }
}

// ModuleFormat_generated.h:3854-4223 (Decl). info is DeclInfo union.
public class PackageFormat_Decl <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetKind(): UInt16 { return GetField(MF_DECL_VT_KIND, MF_DECL_KIND_INVALID_DECL) }
    public func GetGenericDecl(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_GENERICDECL)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }
    public func GetGeneric(): Option<PackageFormat_Generic> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_GENERIC)) { Some(PackageFormat_Generic(data, p)) } else { None }
    }
    public func GetAttributes(): Option<Vector<UInt64>> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_ATTRIBUTES)) { Some(Vector<UInt64>(data, p)) } else { None }
    }
    public func GetAnnotations(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_ANNOTATIONS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetType(): UInt32 { return GetField(MF_DECL_VT_TYPE, 0u32) }
    public func GetMangledName(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_MANGLEDNAME)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetExportId(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_EXPORTID)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetMangledBeforeSema(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_MANGLEDBEFORESEMA)) { Some(FlatBufferString(data, p)) } else { None }
    }
    func GetInfoType(): UInt8 { return GetField(MF_DECL_VT_INFO_TYPE, 0u8) }
    func GetInfo(): Option<Int64> { return GetPointer(MF_DECL_VT_INFO) }
    public func GetDependencies(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_DECL_VT_DEPENDENCIES)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }

    public func GetInfoAsClassInfo(): Option<PackageFormat_ClassInfo> {
        return if (GetInfoType() == MF_DECL_INFO_CLASS_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ClassInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsInterfaceInfo(): Option<PackageFormat_InterfaceInfo> {
        return if (GetInfoType() == MF_DECL_INFO_INTERFACE_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_InterfaceInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsStructInfo(): Option<PackageFormat_StructInfo> {
        return if (GetInfoType() == MF_DECL_INFO_STRUCT_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_StructInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsEnumInfo(): Option<PackageFormat_EnumInfo> {
        return if (GetInfoType() == MF_DECL_INFO_ENUM_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_EnumInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsExtendInfo(): Option<PackageFormat_ExtendInfo> {
        return if (GetInfoType() == MF_DECL_INFO_EXTEND_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ExtendInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsPropInfo(): Option<PackageFormat_PropInfo> {
        return if (GetInfoType() == MF_DECL_INFO_PROP_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_PropInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsVarInfo(): Option<PackageFormat_VarInfo> {
        return if (GetInfoType() == MF_DECL_INFO_VAR_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_VarInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsVarWithPatternInfo(): Option<PackageFormat_VarWithPatternInfo> {
        return if (GetInfoType() == MF_DECL_INFO_VAR_WITH_PATTERN_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_VarWithPatternInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsParamInfo(): Option<PackageFormat_ParamInfo> {
        return if (GetInfoType() == MF_DECL_INFO_PARAM_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ParamInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsFuncInfo(): Option<PackageFormat_FuncInfo> {
        return if (GetInfoType() == MF_DECL_INFO_FUNC_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_FuncInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsAliasInfo(): Option<PackageFormat_AliasInfo> {
        return if (GetInfoType() == MF_DECL_INFO_ALIAS_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_AliasInfo(data, p)) } else { None } } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt16>(verifier, MF_DECL_VT_KIND, 2) &&
            VerifyField<Bool>(verifier, MF_DECL_VT_ISTOPLEVEL, 1) &&
            VerifyOffset(verifier, MF_DECL_VT_PLUGINMETA) &&
            verifier.VerifyVector(GetPointer(MF_DECL_VT_PLUGINMETA), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_DECL_VT_PLUGINMETA),
                {p: Int64, v: VerifierTemplate => PluginSymbolMetaTable(data, p).verify(v)}) &&
            VerifyField<Bool>(verifier, MF_DECL_VT_ISRAWIDENTIFIER, 1) &&
            VerifyOffset(verifier, MF_DECL_VT_FULLPKGNAME) &&
            verifier.VerifyString(GetPointer(MF_DECL_VT_FULLPKGNAME)) &&
            VerifyOffset(verifier, MF_DECL_VT_GENERICDECL) &&
            verifier.VerifyTable(GetPointer(MF_DECL_VT_GENERICDECL),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_DECL_VT_GENERIC) &&
            verifier.VerifyTable(GetPointer(MF_DECL_VT_GENERIC),
                {p: Int64, v: VerifierTemplate => PackageFormat_Generic(data, p).Verify(v)}) &&
            VerifyStructField(verifier, MF_DECL_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_DECL_VT_END, 20, 4) &&
            VerifyOffset(verifier, MF_DECL_VT_IDENTIFIER) &&
            verifier.VerifyString(GetPointer(MF_DECL_VT_IDENTIFIER)) &&
            VerifyStructField(verifier, MF_DECL_VT_IDENTIFIERPOS, 20, 4) &&
            VerifyOffset(verifier, MF_DECL_VT_ATTRIBUTES) &&
            verifier.VerifyVector(GetPointer(MF_DECL_VT_ATTRIBUTES), 8) &&
            VerifyOffset(verifier, MF_DECL_VT_ANNOTATIONS) &&
            verifier.VerifyVector(GetPointer(MF_DECL_VT_ANNOTATIONS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_DECL_VT_ANNOTATIONS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Anno(data, p).Verify(v)}) &&
            VerifyField<UInt32>(verifier, MF_DECL_VT_TYPE, 4) &&
            VerifyOffset(verifier, MF_DECL_VT_MANGLEDNAME) &&
            verifier.VerifyString(GetPointer(MF_DECL_VT_MANGLEDNAME)) &&
            VerifyOffset(verifier, MF_DECL_VT_EXPORTID) &&
            verifier.VerifyString(GetPointer(MF_DECL_VT_EXPORTID)) &&
            VerifyOffset(verifier, MF_DECL_VT_MANGLEDBEFORESEMA) &&
            verifier.VerifyString(GetPointer(MF_DECL_VT_MANGLEDBEFORESEMA)) &&
            VerifyStructField(verifier, MF_DECL_VT_HASH, 40, 8) &&
            VerifyField<UInt8>(verifier, MF_DECL_VT_INFO_TYPE, 1) &&
            VerifyOffset(verifier, MF_DECL_VT_INFO) &&
            VerifyDeclInfo(data, verifier, GetInfo(), GetInfoType()) &&
            VerifyOffset(verifier, MF_DECL_VT_DEPENDENCIES) &&
            verifier.VerifyVector(GetPointer(MF_DECL_VT_DEPENDENCIES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_DECL_VT_DEPENDENCIES),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyOffset(verifier, 42) &&
            verifier.VerifyTable(GetPointer(42),
                { p: Int64, v: VerifierTemplate => PackageFormat_Mode(data, p).Verify(v) }) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4225-4314 (Anno).
public class PackageFormat_Anno <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetTarget(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_ANNO_VT_TARGET)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt16>(verifier, MF_ANNO_VT_KIND, 2) &&
            VerifyOffset(verifier, MF_ANNO_VT_IDENTIFIER) &&
            verifier.VerifyString(GetPointer(MF_ANNO_VT_IDENTIFIER)) &&
            VerifyOffset(verifier, MF_ANNO_VT_ARGS) &&
            verifier.VerifyVector(GetPointer(MF_ANNO_VT_ARGS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_ANNO_VT_ARGS),
                {p: Int64, v: VerifierTemplate => PackageFormat_AnnoArg(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_ANNO_VT_TARGET) &&
            verifier.VerifyTable(GetPointer(MF_ANNO_VT_TARGET),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4316-4376 (AnnoArg).
class PackageFormat_AnnoArg <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_ANNO_ARG_VT_NAME) &&
            verifier.VerifyString(GetPointer(MF_ANNO_ARG_VT_NAME)) &&
            VerifyField<UInt32>(verifier, MF_ANNO_ARG_VT_EXPR, 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4379-4420 (CallInfo).
class PackageFormat_CallInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_CALL_INFO_VT_HASSIDEEFFECT, 1) &&
            VerifyField<UInt8>(verifier, MF_CALL_INFO_VT_CALLKIND, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4430-4462 (UnaryInfo).
class PackageFormat_UnaryInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt8>(verifier, MF_UNARY_INFO_VT_OP, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4471-4503 (BinaryInfo).
class PackageFormat_BinaryInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt8>(verifier, MF_BINARY_INFO_VT_OP, 1) &&
            VerifyField<Bool>(verifier, MF_BINARY_INFO_VT_HASSIDEEFFECT, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4512-4544 (IncOrDecInfo).
class PackageFormat_IncOrDecInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt8>(verifier, MF_INC_OR_DEC_INFO_VT_OP, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4553-4599 (LitConstInfo).
class PackageFormat_LitConstInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_LIT_CONST_INFO_VT_STRVALUE) &&
            verifier.VerifyString(GetPointer(MF_LIT_CONST_INFO_VT_STRVALUE)) &&
            VerifyField<UInt8>(verifier, MF_LIT_CONST_INFO_VT_CONSTKIND, 1) &&
            VerifyField<UInt8>(verifier, MF_LIT_CONST_INFO_VT_STRKIND, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4628-4699 (ReferenceInfo).
public class PackageFormat_ReferenceInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetTarget(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_REFERENCE_INFO_VT_TARGET)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }
    public func GetInstTys(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_REFERENCE_INFO_VT_INSTTYS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetMatchedParentTy(): UInt32 { return GetField(MF_REFERENCE_INFO_VT_MATCHEDPARENTTY, 0u32) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_REFERENCE_INFO_VT_REFERENCE) &&
            verifier.VerifyString(GetPointer(MF_REFERENCE_INFO_VT_REFERENCE)) &&
            VerifyOffset(verifier, MF_REFERENCE_INFO_VT_TARGET) &&
            verifier.VerifyTable(GetPointer(MF_REFERENCE_INFO_VT_TARGET),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_REFERENCE_INFO_VT_INSTTYS) &&
            verifier.VerifyVector(GetPointer(MF_REFERENCE_INFO_VT_INSTTYS), 4) &&
            VerifyField<UInt32>(verifier, MF_REFERENCE_INFO_VT_MATCHEDPARENTTY, 4) &&
            VerifyField<Bool>(verifier, MF_REFERENCE_INFO_VT_ISRAW, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4718-4759 (LambdaInfo). funcBody is required.
class PackageFormat_LambdaInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffsetRequired(verifier, MF_LAMBDA_INFO_VT_FUNCBODY) &&
            verifier.VerifyTable(GetPointer(MF_LAMBDA_INFO_VT_FUNCBODY),
                {p: Int64, v: VerifierTemplate => PackageFormat_FuncBody(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_LAMBDA_INFO_VT_SUPPORTMOCK, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4771-4812 (AssignInfo).
class PackageFormat_AssignInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_ASSIGN_INFO_VT_ISCOMPOUND, 1) &&
            VerifyField<UInt8>(verifier, MF_ASSIGN_INFO_VT_OP, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4822-4863 (ArrayInfo).
public class PackageFormat_ArrayInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetInitFunc(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_ARRAY_INFO_VT_INITFUNC)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_ARRAY_INFO_VT_INITFUNC) &&
            verifier.VerifyTable(GetPointer(MF_ARRAY_INFO_VT_INITFUNC),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_ARRAY_INFO_VT_ISVALUEARRAY, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4874-4906 (JumpInfo).
class PackageFormat_JumpInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_JUMP_INFO_VT_ISBREAK, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4915-4956 (FuncArgInfo).
class PackageFormat_FuncArgInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_FUNC_ARG_INFO_VT_WITHINOUT, 1) &&
            VerifyField<Bool>(verifier, MF_FUNC_ARG_INFO_VT_ISDEFAULTVAL, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:4966-4998 (SubscriptInfo).
class PackageFormat_SubscriptInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_SUBSCRIPT_INFO_VT_ISTUPLEACCESS, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5007-5039 (MatchInfo).
class PackageFormat_MatchInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Bool>(verifier, MF_MATCH_INFO_VT_MATCHMODE, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5048-5089 (BlockInfo).
class PackageFormat_BlockInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_BLOCK_INFO_VT_ISEXPR) &&
            verifier.VerifyVector(GetPointer(MF_BLOCK_INFO_VT_ISEXPR), 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5099-5156 (TryInfo).
public class PackageFormat_TryInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetPatterns(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_TRY_INFO_VT_PATTERNS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetHandlerPatterns(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_TRY_INFO_VT_HANDLER_PATTERNS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetHandlerResultTys(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_TRY_INFO_VT_HANDLER_RESULT_TYS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_TRY_INFO_VT_RESOURCES) &&
            verifier.VerifyVector(GetPointer(MF_TRY_INFO_VT_RESOURCES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_TRY_INFO_VT_RESOURCES),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_TRY_INFO_VT_PATTERNS) &&
            verifier.VerifyVector(GetPointer(MF_TRY_INFO_VT_PATTERNS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_TRY_INFO_VT_PATTERNS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_TRY_INFO_VT_HANDLER_PATTERNS) &&
            verifier.VerifyVector(GetPointer(MF_TRY_INFO_VT_HANDLER_PATTERNS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_TRY_INFO_VT_HANDLER_PATTERNS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_TRY_INFO_VT_HANDLER_BLOCKS) &&
            verifier.VerifyVector(GetPointer(MF_TRY_INFO_VT_HANDLER_BLOCKS), 4) &&
            VerifyOffset(verifier, MF_TRY_INFO_VT_HANDLER_RESULT_TYS) &&
            verifier.VerifyVector(GetPointer(MF_TRY_INFO_VT_HANDLER_RESULT_TYS), 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5166-5208 (LetPatternDestructorInfo).
public class PackageFormat_LetPatternDestructorInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetPatterns(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_LET_PATTERN_DESTRUCTOR_INFO_VT_PATTERNS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_LET_PATTERN_DESTRUCTOR_INFO_VT_PATTERNS) &&
            verifier.VerifyVector(GetPointer(MF_LET_PATTERN_DESTRUCTOR_INFO_VT_PATTERNS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_LET_PATTERN_DESTRUCTOR_INFO_VT_PATTERNS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5218-5259 (ForInInfo).
public class PackageFormat_ForInInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetPattern(): Option<PackageFormat_Pattern> {
        return if (let Some(p) <- GetPointer(MF_FOR_IN_INFO_VT_PATTERN)) { Some(PackageFormat_Pattern(data, p)) } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FOR_IN_INFO_VT_PATTERN) &&
            verifier.VerifyTable(GetPointer(MF_FOR_IN_INFO_VT_PATTERN),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            VerifyField<UInt8>(verifier, MF_FOR_IN_INFO_VT_FORINKIND, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5270-5312 (MatchCaseInfo).
public class PackageFormat_MatchCaseInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetPatterns(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_MATCH_CASE_INFO_VT_PATTERNS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_MATCH_CASE_INFO_VT_PATTERNS) &&
            verifier.VerifyVector(GetPointer(MF_MATCH_CASE_INFO_VT_PATTERNS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_MATCH_CASE_INFO_VT_PATTERNS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5322-5354 (SpawnInfo).
class PackageFormat_SpawnInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_SPAWN_INFO_VT_FUTURE) &&
            verifier.VerifyTable(GetPointer(MF_SPAWN_INFO_VT_FUTURE),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5364-5645 (Expr). info is ExprInfo union.
public class PackageFormat_Expr <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetKind(): UInt16 { return GetField(MF_EXPR_VT_KIND, MF_EXPR_KIND_INVALID_EXPR) }
    public func GetMapExpr(): UInt32 { return GetField(MF_EXPR_VT_MAPEXPR, 0u32) }
    public func GetOperands(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_EXPR_VT_OPERANDS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetType(): UInt32 { return GetField(MF_EXPR_VT_TYPE, 0u32) }
    func GetInfoType(): UInt8 { return GetField(MF_EXPR_VT_INFO_TYPE, 0u8) }
    func GetInfo(): Option<Int64> { return GetPointer(MF_EXPR_VT_INFO) }

    public func GetInfoAsReferenceInfo(): Option<PackageFormat_ReferenceInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_REFERENCE_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ReferenceInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsArrayInfo(): Option<PackageFormat_ArrayInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_ARRAY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ArrayInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsTryInfo(): Option<PackageFormat_TryInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_TRY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_TryInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsLetPatternDestructorInfo(): Option<PackageFormat_LetPatternDestructorInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_LET_PATTERN_DESTRUCTOR_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_LetPatternDestructorInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsForInInfo(): Option<PackageFormat_ForInInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_FOR_IN_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ForInInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsMatchCaseInfo(): Option<PackageFormat_MatchCaseInfo> {
        return if (GetInfoType() == MF_EXPR_INFO_MATCH_CASE_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_MatchCaseInfo(data, p)) } else { None } } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt16>(verifier, MF_EXPR_VT_KIND, 2) &&
            VerifyStructField(verifier, MF_EXPR_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_EXPR_VT_END, 20, 4) &&
            VerifyField<UInt32>(verifier, MF_EXPR_VT_MAPEXPR, 4) &&
            VerifyOffset(verifier, MF_EXPR_VT_OPERANDS) &&
            verifier.VerifyVector(GetPointer(MF_EXPR_VT_OPERANDS), 4) &&
            VerifyField<UInt32>(verifier, MF_EXPR_VT_TYPE, 4) &&
            VerifyField<UInt8>(verifier, MF_EXPR_VT_OVERFLOWPOLICY, 1) &&
            VerifyField<UInt8>(verifier, MF_EXPR_VT_INFO_TYPE, 1) &&
            VerifyOffset(verifier, MF_EXPR_VT_INFO) &&
            VerifyExprInfo(data, verifier, GetInfo(), GetInfoType()) &&
            VerifyOffset(verifier, 22) &&
            verifier.VerifyTable(GetPointer(22),
                { p: Int64, v: VerifierTemplate => PackageFormat_Mode(data, p).Verify(v) }) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5646-5812 (Pattern). values is [ConstValue].
public class PackageFormat_Pattern <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetKind(): Int8 { return GetField(MF_PATTERN_VT_KIND, MF_PATTERN_KIND_INVALID_PATTERN) }
    public func GetPatterns(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PATTERN_VT_PATTERNS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetTypes(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_PATTERN_VT_TYPES)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func GetTypeMode(index: UInt32): UInt8 {
        let ptr = GetPointer(MF_PATTERN_VT_TYMODES) ?? return 0u8
        let modes = Vector<Offset<Any>>(data, ptr)
        if (index >= modes.size()) { return 0u8 }
        return PackageFormat_Mode(data, modes.GetOffset(index)).Local()
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Int8>(verifier, MF_PATTERN_VT_KIND, 1) &&
            VerifyStructField(verifier, MF_PATTERN_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_PATTERN_VT_END, 20, 4) &&
            VerifyOffset(verifier, MF_PATTERN_VT_PATTERNS) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_PATTERNS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PATTERN_VT_PATTERNS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Pattern(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PATTERN_VT_TYPES) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_TYPES), 4) &&
            VerifyOffset(verifier, MF_PATTERN_VT_EXPRS) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_EXPRS), 4) &&
            VerifyOffset(verifier, MF_PATTERN_VT_VALUES_TYPE) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_VALUES_TYPE), 1) &&
            VerifyOffset(verifier, MF_PATTERN_VT_VALUES) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_VALUES), 4) &&
            VerifyConstValueVector(data, verifier, GetPointer(MF_PATTERN_VT_VALUES), GetPointer(MF_PATTERN_VT_VALUES_TYPE)) &&
            VerifyField<Bool>(verifier, MF_PATTERN_VT_MATCHBEFORERUNTIME, 1) &&
            VerifyField<Bool>(verifier, MF_PATTERN_VT_NEEDRUNTIMETYPECHECK, 1) &&
            VerifyOffset(verifier, MF_PATTERN_VT_TYMODES) &&
            verifier.VerifyVector(GetPointer(MF_PATTERN_VT_TYMODES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PATTERN_VT_TYMODES),
                {p: Int64, v: VerifierTemplate => PackageFormat_Mode(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

private class PackageFormat_Mode <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
    func Local(): UInt8 { return GetField(MF_MODE_VT_LOCAL, 0u8) }
    func Verify(v: VerifierTemplate): Bool {
        return VerifyTableStart(v) && VerifyField<UInt8>(v, MF_MODE_VT_LOCAL, 1) && Local() <= 2u8 && v.EndTable()
    }
}

// ModuleFormat_generated.h:5815-5856 (FuncTyInfo).
public class PackageFormat_FuncTyInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    private func ParamModes(): Option<Vector<Offset<Any>>> {
        if (let Some(p) <- GetPointer(MF_FUNC_TY_INFO_VT_TYPEARGSMODE)) { return Some(Vector<Offset<Any>>(data, p)) }
        return None
    }
    public func GetParamModes(): Array<UInt8> {
        let vec = ParamModes() ?? return []
        return Array<UInt8>(Int64(vec.size()), { i =>
            PackageFormat_Mode(data, vec.GetOffset(UInt32(i))).Local()
        })
    }
    public func GetRetMode(): UInt8 {
        let p = GetPointer(MF_FUNC_TY_INFO_VT_RETTYMODE) ?? return 0u8
        return PackageFormat_Mode(data, p).Local()
    }
    public func VerifyModes(arity: UInt32, v: VerifierTemplate): Bool {
        let ok = VerifyOffset(v, MF_FUNC_TY_INFO_VT_TYPEARGSMODE) &&
            v.VerifyVector(GetPointer(MF_FUNC_TY_INFO_VT_TYPEARGSMODE), 4) &&
            v.VerifyVectorOfTables(GetPointer(MF_FUNC_TY_INFO_VT_TYPEARGSMODE),
                { p: Int64, w: VerifierTemplate => PackageFormat_Mode(data, p).Verify(w) }) &&
            VerifyOffset(v, MF_FUNC_TY_INFO_VT_RETTYMODE) &&
            v.VerifyTable(GetPointer(MF_FUNC_TY_INFO_VT_RETTYMODE),
                { p: Int64, w: VerifierTemplate => PackageFormat_Mode(data, p).Verify(w) })
        if (!ok) { return false }
        if (let Some(modes) <- ParamModes()) { return modes.size() == arity }
        return true
    }
    public func GetRetType(): UInt32 { return GetField(MF_FUNC_TY_INFO_VT_RETTYPE, 0u32) }
    public func GetIsC(): Bool { return GetField(MF_FUNC_TY_INFO_VT_ISC, false) }
    public func GetHasVariableLenArg(): Bool { return GetField(MF_FUNC_TY_INFO_VT_HASVARIABLELENARG, false) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt32>(verifier, MF_FUNC_TY_INFO_VT_RETTYPE, 4) &&
            VerifyField<Bool>(verifier, MF_FUNC_TY_INFO_VT_ISC, 1) &&
            VerifyField<Bool>(verifier, MF_FUNC_TY_INFO_VT_HASVARIABLELENARG, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5876-5917 (CompositeTyInfo).
public class PackageFormat_CompositeTyInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetDeclPtr(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_COMPOSITE_TY_INFO_VT_DECLPTR)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }
    public func GetIsThisTy(): Bool { return GetField(MF_COMPOSITE_TY_INFO_VT_ISTHISTY, false) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_COMPOSITE_TY_INFO_VT_DECLPTR) &&
            verifier.VerifyTable(GetPointer(MF_COMPOSITE_TY_INFO_VT_DECLPTR),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyField<Bool>(verifier, MF_COMPOSITE_TY_INFO_VT_ISTHISTY, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5928-5981 (GenericTyInfo).
public class PackageFormat_GenericTyInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetDeclPtr(): Option<PackageFormat_FullId> {
        return if (let Some(p) <- GetPointer(MF_GENERIC_TY_INFO_VT_DECLPTR)) { Some(PackageFormat_FullId(data, p)) } else { None }
    }
    public func GetUpperBounds(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_GENERIC_TY_INFO_VT_UPPERBOUNDS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_GENERIC_TY_INFO_VT_DECLPTR) &&
            verifier.VerifyTable(GetPointer(MF_GENERIC_TY_INFO_VT_DECLPTR),
                {p: Int64, v: VerifierTemplate => PackageFormat_FullId(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_GENERIC_TY_INFO_VT_UPPERBOUNDS) &&
            verifier.VerifyVector(GetPointer(MF_GENERIC_TY_INFO_VT_UPPERBOUNDS), 4) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:5992-6030 (ArrayTyInfo).
public class PackageFormat_ArrayTyInfo <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetDimsOrSize(): Int64 { return GetField(MF_ARRAY_TY_INFO_VT_DIMSORSIZE, 0) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<Int64>(verifier, MF_ARRAY_TY_INFO_VT_DIMSORSIZE, 8) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6033-6147 (SemaTy). info is SemaTyInfo union.
public class PackageFormat_SemaTy <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetKind(): UInt16 { return GetField(MF_SEMA_TY_VT_KIND, MF_TYPE_KIND_UNIT) }
    public func GetTypeArgs(): Option<Vector<UInt32>> {
        return if (let Some(p) <- GetPointer(MF_SEMA_TY_VT_TYPEARGS)) { Some(Vector<UInt32>(data, p)) } else { None }
    }
    public func VerifyFunctionModes(v: VerifierTemplate): Bool {
        let info = GetInfoAsFuncTyInfo() ?? return GetKind() != MF_TYPE_KIND_FUNC
        let args = GetTypeArgs()
        return info.VerifyModes(if (let Some(a) <- args) { a.size() } else { 0u32 }, v)
    }
    func GetInfoType(): UInt8 { return GetField(MF_SEMA_TY_VT_INFO_TYPE, 0u8) }
    func GetInfo(): Option<Int64> { return GetPointer(MF_SEMA_TY_VT_INFO) }

    public func GetInfoAsFuncTyInfo(): Option<PackageFormat_FuncTyInfo> {
        return if (GetInfoType() == MF_SEMA_TY_INFO_FUNC_TY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_FuncTyInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsCompositeTyInfo(): Option<PackageFormat_CompositeTyInfo> {
        return if (GetInfoType() == MF_SEMA_TY_INFO_COMPOSITE_TY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_CompositeTyInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsGenericTyInfo(): Option<PackageFormat_GenericTyInfo> {
        return if (GetInfoType() == MF_SEMA_TY_INFO_GENERIC_TY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_GenericTyInfo(data, p)) } else { None } } else { None }
    }
    public func GetInfoAsArrayTyInfo(): Option<PackageFormat_ArrayTyInfo> {
        return if (GetInfoType() == MF_SEMA_TY_INFO_ARRAY_TY_INFO) { if (let Some(p) <- GetInfo()) { Some(PackageFormat_ArrayTyInfo(data, p)) } else { None } } else { None }
    }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt16>(verifier, MF_SEMA_TY_VT_KIND, 2) &&
            VerifyOffset(verifier, MF_SEMA_TY_VT_TYPEARGS) &&
            verifier.VerifyVector(GetPointer(MF_SEMA_TY_VT_TYPEARGS), 4) &&
            VerifyField<UInt8>(verifier, MF_SEMA_TY_VT_INFO_TYPE, 1) &&
            VerifyOffset(verifier, MF_SEMA_TY_VT_INFO) &&
            VerifySemaTyInfo(data, verifier, GetInfo(), GetInfoType()) &&
            VerifyFunctionModes(verifier) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6150-6299 (ImportSpec).
class PackageFormat_ImportSpec <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    @When[test]
    func GetIdentifier(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_IMPORT_SPEC_VT_IDENTIFIER)) { Some(FlatBufferString(data, p)) } else { None }
    }
    @When[test]
    func GetWithImplicitExport(): Bool { return GetField(MF_IMPORT_SPEC_VT_WITHIMPLICITEXPORT, true) }
    @When[test]
    func GetIsImplicitAdd(): Bool { return GetField(MF_IMPORT_SPEC_VT_ISIMPLICITADD, false) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyStructField(verifier, MF_IMPORT_SPEC_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_IMPORT_SPEC_VT_END, 20, 4) &&
            VerifyOffset(verifier, MF_IMPORT_SPEC_VT_PREFIXPATHS) &&
            verifier.VerifyVector(GetPointer(MF_IMPORT_SPEC_VT_PREFIXPATHS), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_IMPORT_SPEC_VT_PREFIXPATHS)) &&
            VerifyOffset(verifier, MF_IMPORT_SPEC_VT_IDENTIFIER) &&
            verifier.VerifyString(GetPointer(MF_IMPORT_SPEC_VT_IDENTIFIER)) &&
            VerifyOffset(verifier, MF_IMPORT_SPEC_VT_ASIDENTIFIER) &&
            verifier.VerifyString(GetPointer(MF_IMPORT_SPEC_VT_ASIDENTIFIER)) &&
            VerifyField<UInt8>(verifier, MF_IMPORT_SPEC_VT_REEXPORT, 1) &&
            VerifyField<Bool>(verifier, MF_IMPORT_SPEC_VT_ISDECL, 1) &&
            VerifyField<Bool>(verifier, MF_IMPORT_SPEC_VT_HASDOUBLECOLON, 1) &&
            VerifyField<Bool>(verifier, MF_IMPORT_SPEC_VT_WITHIMPLICITEXPORT, 1) &&
            VerifyImportSpecImplicitAdd(data, pos) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6302-6344 (Imports).
class PackageFormat_Imports <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_IMPORTS_VT_IMPORTSPECS) &&
            verifier.VerifyVector(GetPointer(MF_IMPORTS_VT_IMPORTSPECS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_IMPORTS_VT_IMPORTSPECS),
                {p: Int64, v: VerifierTemplate => PackageFormat_ImportSpec(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6354-6396 (FeatureId).
class PackageFormat_FeatureId <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FEATURE_ID_VT_IDENTIFIERS) &&
            verifier.VerifyVector(GetPointer(MF_FEATURE_ID_VT_IDENTIFIERS), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_FEATURE_ID_VT_IDENTIFIERS)) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6406-6448 (FeaturesSet).
class PackageFormat_FeaturesSet <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FEATURES_SET_VT_FEATURES) &&
            verifier.VerifyVector(GetPointer(MF_FEATURES_SET_VT_FEATURES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_FEATURES_SET_VT_FEATURES),
                {p: Int64, v: VerifierTemplate => PackageFormat_FeatureId(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6458-6497 (FeaturesDirective).
class PackageFormat_FeaturesDirective <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_FEATURES_DIRECTIVE_VT_FEATURESSET) &&
            verifier.VerifyTable(GetPointer(MF_FEATURES_DIRECTIVE_VT_FEATURESSET),
                {p: Int64, v: VerifierTemplate => PackageFormat_FeaturesSet(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6500-6569 (FileInfo).
class PackageFormat_FileInfo <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt32>(verifier, MF_FILE_INFO_VT_FILEID, 4) &&
            VerifyStructField(verifier, MF_FILE_INFO_VT_BEGIN, 20, 4) &&
            VerifyStructField(verifier, MF_FILE_INFO_VT_END, 20, 4) &&
            VerifyOffset(verifier, MF_FILE_INFO_VT_FEATURE) &&
            verifier.VerifyTable(GetPointer(MF_FILE_INFO_VT_FEATURE),
                {p: Int64, v: VerifierTemplate => PackageFormat_FeaturesDirective(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6572-6613 (CompilationOptions).
class PackageFormat_CompilationOptions <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyField<UInt8>(verifier, MF_COMPILATION_OPTIONS_VT_OPTIMIZATION_LEVEL, 1) &&
            VerifyField<Bool>(verifier, MF_COMPILATION_OPTIONS_VT_DEBUG, 1) &&
            verifier.EndTable()
    }
}

// ModuleFormat_generated.h:6623-6698 (Package, root table).
public class PackageFormat_Package <: Table {
    public init(data: Array<UInt8>, pos: Int64) { super(data, pos) }

    public func GetVersion(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_VERSION)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetCjoVersion(): Option<PackageFormat_CjoVersion> {
        return if (let Some(p) <- GetStruct(MF_PACKAGE_VT_CJOVERSION)) { Some(PackageFormat_CjoVersion(data, p)) } else { None }
    }
    public func GetFullPkgName(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_FULLPKGNAME)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetExportHashes(): Option<CjoExportHashes> {
        let offset = GetStruct(MF_PACKAGE_VT_EXPORT_HASHES_V1) ?? return None
        return Some(CjoExportHashes(ReadScalar(data, offset, 0u64), ReadScalar(data, offset + 8, 0u64)))
    }
    public func GetPkgDepInfo(): Option<FlatBufferString> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_PKGDEPINFO)) { Some(FlatBufferString(data, p)) } else { None }
    }
    public func GetImports(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_IMPORTS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetAllFiles(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_ALLFILES)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetAllTypes(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_ALLTYPES)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetAllDecls(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_ALLDECLS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    public func GetAllExprs(): Option<Vector<Offset<Any>>> {
        return if (let Some(p) <- GetPointer(MF_PACKAGE_VT_ALLEXPRS)) { Some(Vector<Offset<Any>>(data, p)) } else { None }
    }
    func Verify(verifier: VerifierTemplate): Bool {
        return VerifyTableStart(verifier) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_VERSION) &&
            verifier.VerifyString(GetPointer(MF_PACKAGE_VT_VERSION)) &&
            VerifyStructField(verifier, MF_PACKAGE_VT_CJOVERSION, 3, 1) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_FULLPKGNAME) &&
            verifier.VerifyString(GetPointer(MF_PACKAGE_VT_FULLPKGNAME)) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_PKGDEPINFO) &&
            verifier.VerifyString(GetPointer(MF_PACKAGE_VT_PKGDEPINFO)) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_IMPORTS) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_IMPORTS), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_PACKAGE_VT_IMPORTS)) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLFILES) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLFILES), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_PACKAGE_VT_ALLFILES)) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLFILEIMPORTS) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLFILEIMPORTS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLFILEIMPORTS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Imports(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLTYPES) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLTYPES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLTYPES),
                {p: Int64, v: VerifierTemplate => PackageFormat_SemaTy(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLDECLS) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLDECLS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLDECLS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Decl(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLEXPRS) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLEXPRS), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLEXPRS),
                {p: Int64, v: VerifierTemplate => PackageFormat_Expr(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLVALUES) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLVALUES), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLVALUES),
                {p: Int64, v: VerifierTemplate => PackageFormat_CompositeValue(data, p).Verify(v)}) &&
            VerifyField<UInt8>(verifier, MF_PACKAGE_VT_KIND, 1) &&
            VerifyField<UInt8>(verifier, MF_PACKAGE_VT_ACCESS, 1) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_MODULENAME) &&
            verifier.VerifyString(GetPointer(MF_PACKAGE_VT_MODULENAME)) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLFILEINFO) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLFILEINFO), 4) &&
            verifier.VerifyVectorOfTables(GetPointer(MF_PACKAGE_VT_ALLFILEINFO),
                {p: Int64, v: VerifierTemplate => PackageFormat_FileInfo(data, p).Verify(v)}) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_ALLDEPENDENTSTDPKGS) &&
            verifier.VerifyVector(GetPointer(MF_PACKAGE_VT_ALLDEPENDENTSTDPKGS), 4) &&
            verifier.VerifyVectorOfStrings(GetPointer(MF_PACKAGE_VT_ALLDEPENDENTSTDPKGS)) &&
            VerifyStructField(verifier, MF_PACKAGE_VT_EXPORT_HASHES_V1, 16, 8) &&
            VerifyOffset(verifier, MF_PACKAGE_VT_OPTIONS) &&
            verifier.VerifyTable(GetPointer(MF_PACKAGE_VT_OPTIONS),
                {p: Int64, v: VerifierTemplate => PackageFormat_CompilationOptions(data, p).Verify(v)}) &&
            verifier.EndTable()
    }
}

// Verifies the buffer root. ModuleFormat_generated.h:6722-6730 (VerifyPackageBuffer).
// data is the same byte array the verifier wraps; C++ recovers it from the
// Verifier internally, Cangjie passes it alongside.
func VerifyPackageBuffer(data: Array<UInt8>, verifier: VerifierTemplate): Bool {
    return verifier.VerifyBuffer({p: Int64, v: VerifierTemplate => PackageFormat_Package(data, p).Verify(v)})
}

// ModuleFormat_generated.h:6900-6948 (VerifyConstValue). Struct members verify
// as inline structs at the resolved offset; ArrayValue as a table; StringValue
// as a string; CompositeValue as an inline CompositeValueIndex struct.
func VerifyConstValue(data: Array<UInt8>, verifier: VerifierTemplate, obj: Option<Int64>, ty: UInt8): Bool {
    // An if-chain, not `match`, because a `case CONST =>` arm binds the scrutinee
    // to CONST rather than comparing against the named constant.
    if (ty == MF_CONST_VALUE_INT8_VALUE) { return VerifyUnionStruct(verifier, obj, 1, 1) }
    if (ty == MF_CONST_VALUE_UINT8_VALUE) { return VerifyUnionStruct(verifier, obj, 1, 1) }
    if (ty == MF_CONST_VALUE_INT16_VALUE) { return VerifyUnionStruct(verifier, obj, 2, 2) }
    if (ty == MF_CONST_VALUE_UINT16_VALUE) { return VerifyUnionStruct(verifier, obj, 2, 2) }
    if (ty == MF_CONST_VALUE_INT32_VALUE) { return VerifyUnionStruct(verifier, obj, 4, 4) }
    if (ty == MF_CONST_VALUE_UINT32_VALUE) { return VerifyUnionStruct(verifier, obj, 4, 4) }
    if (ty == MF_CONST_VALUE_INT64_VALUE) { return VerifyUnionStruct(verifier, obj, 8, 8) }
    if (ty == MF_CONST_VALUE_UINT64_VALUE) { return VerifyUnionStruct(verifier, obj, 8, 8) }
    if (ty == MF_CONST_VALUE_FLOAT32_VALUE) { return VerifyUnionStruct(verifier, obj, 4, 4) }
    if (ty == MF_CONST_VALUE_FLOAT64_VALUE) { return VerifyUnionStruct(verifier, obj, 8, 8) }
    if (ty == MF_CONST_VALUE_ARRAY_VALUE) {
        return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ArrayValue(data, p).Verify(v)})
    }
    if (ty == MF_CONST_VALUE_STRING_VALUE) { return verifier.VerifyString(obj) }
    if (ty == MF_CONST_VALUE_COMPOSITE_VALUE) { return VerifyUnionStruct(verifier, obj, 4, 4) }
    return true
}

// ModuleFormat_generated.h:6950-6960 (VerifyConstValueVector).
func VerifyConstValueVector(data: Array<UInt8>, verifier: VerifierTemplate, values: Option<Int64>, types: Option<Int64>): Bool {
    match ((values, types)) {
        case (None, None) => return true
        case (Some(valuesPos), Some(typesPos)) =>
            let valueVec = Vector<Offset<Any>>(data, valuesPos)
            let typeVec = Vector<UInt8>(data, typesPos)
            if (valueVec.size() != typeVec.size()) {
                return false
            }
            var i = 0u32
            while (i < valueVec.size()) {
                let elemPos = valueVec.GetOffset(i)
                let elemType = typeVec.Get(i, 0u8)
                if (!VerifyConstValue(data, verifier, Some(elemPos), elemType)) {
                    return false
                }
                i++
            }
            return true
        case _ => return false
    }
}

// ModuleFormat_generated.h:6962-7017 (VerifyDeclInfo).
func VerifyDeclInfo(data: Array<UInt8>, verifier: VerifierTemplate, obj: Option<Int64>, ty: UInt8): Bool {
    if (ty == MF_DECL_INFO_CLASS_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ClassInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_INTERFACE_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_InterfaceInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_STRUCT_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_StructInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_ENUM_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_EnumInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_EXTEND_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ExtendInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_PROP_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_PropInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_VAR_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_VarInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_VAR_WITH_PATTERN_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_VarWithPatternInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_PARAM_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ParamInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_FUNC_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_FuncInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_BUILT_IN_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_BuiltInInfo(data, p).Verify(v)}) }
    if (ty == MF_DECL_INFO_ALIAS_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_AliasInfo(data, p).Verify(v)}) }
    return true
}

// ModuleFormat_generated.h:7031-7114 (VerifyExprInfo).
func VerifyExprInfo(data: Array<UInt8>, verifier: VerifierTemplate, obj: Option<Int64>, ty: UInt8): Bool {
    if (ty == MF_EXPR_INFO_CALL_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_CallInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_UNARY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_UnaryInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_BINARY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_BinaryInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_INC_OR_DEC_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_IncOrDecInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_LIT_CONST_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_LitConstInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_REFERENCE_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ReferenceInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_LAMBDA_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_LambdaInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_ASSIGN_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_AssignInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_ARRAY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ArrayInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_JUMP_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_JumpInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_FUNC_ARG_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_FuncArgInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_SUBSCRIPT_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_SubscriptInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_MATCH_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_MatchInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_BLOCK_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_BlockInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_TRY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_TryInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_LET_PATTERN_DESTRUCTOR_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_LetPatternDestructorInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_FOR_IN_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ForInInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_MATCH_CASE_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_MatchCaseInfo(data, p).Verify(v)}) }
    if (ty == MF_EXPR_INFO_SPAWN_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_SpawnInfo(data, p).Verify(v)}) }
    return true
}

// ModuleFormat_generated.h:7128-7151 (VerifySemaTyInfo).
func VerifySemaTyInfo(data: Array<UInt8>, verifier: VerifierTemplate, obj: Option<Int64>, ty: UInt8): Bool {
    if (ty == MF_SEMA_TY_INFO_FUNC_TY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_FuncTyInfo(data, p).Verify(v)}) }
    if (ty == MF_SEMA_TY_INFO_COMPOSITE_TY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_CompositeTyInfo(data, p).Verify(v)}) }
    if (ty == MF_SEMA_TY_INFO_GENERIC_TY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_GenericTyInfo(data, p).Verify(v)}) }
    if (ty == MF_SEMA_TY_INFO_ARRAY_TY_INFO) { return verifier.VerifyTable(obj, {p: Int64, v: VerifierTemplate => PackageFormat_ArrayTyInfo(data, p).Verify(v)}) }
    return true
}

// A struct union member is stored by offset; verify the inline struct at the
// resolved position. Mirrors verifier.VerifyField<Struct>(obj, 0, align) with an
// explicit struct size. ModuleFormat_generated.h:6906-6944.
func VerifyUnionStruct(verifier: VerifierTemplate, obj: Option<Int64>, structSize: Int64, align: Int64): Bool {
    return if (let Some(p) <- obj) { verifier.VerifyFieldStruct(p, 0u16, structSize, align) } else { true }
}
