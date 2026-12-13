package cjcj::codegen

import cjcj::chir.*
import std.collection.*

extend ArenaCGDeclarations {
    func GetInt8Ty(): ArenaTypeRef { TypeAt(interner.GetInt8Ty()) }
    func GetInt16Ty(): ArenaTypeRef { TypeAt(interner.GetInt16Ty()) }
    func GetInt32Ty(): ArenaTypeRef { TypeAt(interner.GetInt32Ty()) }
    func GetInt64Ty(): ArenaTypeRef { TypeAt(interner.GetInt64Ty()) }
    func GetUInt32Ty(): ArenaTypeRef { TypeAt(interner.GetUInt32Ty()) }
    func GetUInt8Ty(): ArenaTypeRef { TypeAt(interner.GetUInt8Ty()) }
    func GetFloat32Ty(): ArenaTypeRef { TypeAt(interner.GetFloat32Ty()) }
    func GetFloat64Ty(): ArenaTypeRef { TypeAt(interner.GetFloat64Ty()) }
    func GetBoolTy(): ArenaTypeRef { TypeAt(interner.GetBoolTy()) }
    func GetCStringTy(): ArenaTypeRef { TypeAt(interner.GetCStringTy()) }
    func GetUnitTy(): ArenaTypeRef { TypeAt(interner.GetUnitTy()) }
    func GetNothingType(): ArenaTypeRef { TypeAt(interner.GetNothingTy()) }
    func GetZeroSizedTy(): ArenaTypeRef { TypeAt(interner.GetVArrayTy(interner.GetInt8Ty(), 0)) }
    func GetRefTy(base: ArenaTypeRef): ArenaTypeRef { TypeAt(interner.GetRefTy(base.id)) }
    func GetCPointerTy(base: ArenaTypeRef): ArenaTypeRef { TypeAt(interner.GetCPointerTy(base.id)) }
    func GetRawArrayTy(base: ArenaTypeRef, modal!: ModalInfo = ModalInfo()): ArenaTypeRef {
        let ty = interner.GetRawArrayTy(base.id, 1)
        return TypeAt(interner.WithModal(ty, match (modal.local) {
            case CHIRMode.NONE => 0
            case CHIRMode.MAYBE => 1
            case CHIRMode.MUST => 2
        }))
    }
    func GetFuncTy(args: ArrayList<ArenaTypeRef>, result: ArenaTypeRef, hasVarLenParam!: Bool = false, isCFunc!: Bool = false): ArenaTypeRef {
        TypeAt(interner.GetFuncTy(args.toArray().map({ arg => arg.id }), result.id, isCFunc: isCFunc, hasVarArg: hasVarLenParam))
    }
}

// A type ID plus its reader, independent of LLVM layout. A module's reader
// resolves both the frozen package prefix and its own provisional type IDs.
public struct ArenaTypeRef <: Hashable & Equatable<ArenaTypeRef> {
    let decls: ArenaCGDeclarations
    public let id: ChirTypeId

    init(decls: ArenaCGDeclarations, id: ChirTypeId) {
        this.decls = decls
        this.id = id
    }

    prop use: ArenaCGTypeUse { get() { ArenaCGTypeUse(decls, id) } }
    prop row: TypeSlot { get() { decls.TypeRow(id) } }
    prop kind: TypeKind { get() { row.typeKind } }
    public operator func ==(other: ArenaTypeRef): Bool { id == other.id }
    public func hashCode(): Int64 { Int64(id) }
    public func ToString(): String { use.TypeString() }
    public func GetTypeKind(): TypeKind { kind }
    func IsSameTypeKind(other: ArenaTypeRef): Bool { kind == other.kind }
    func IsNominal(): Bool { row.defId != ARENA_INVALID_ID }
    func IsCustomType(): Bool { IsNominal() }
    func IsBuiltinType(): Bool {
        let idx = TypeKindIndex(kind)
        return (idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_VOID)) ||
            (idx >= TypeKindIndex(TypeKind.TYPE_RAWARRAY) && idx <= TypeKindIndex(TypeKind.TYPE_CSTRING))
    }
    func IsRef(): Bool { IsRef(decls.interner, id) }
    func IsClass(): Bool { IsClass(decls.interner, id) }
    func IsStruct(): Bool { IsStruct(decls.interner, id) }
    func IsEnum(): Bool { IsEnum(decls.interner, id) }
    func IsGeneric(): Bool { IsGeneric(decls.interner, id) }
    func IsFunc(): Bool { IsFunc(decls.interner, id) }
    func IsTuple(): Bool { IsTuple(decls.interner, id) }
    func IsRawArray(): Bool { IsRawArray(decls.interner, id) }
    func IsVArray(): Bool { IsVArray(decls.interner, id) }
    func IsCPointer(): Bool { IsCPointer(decls.interner, id) }
    func IsBox(): Bool { IsBox(decls.interner, id) }
    func IsUnit(): Bool { IsUnit(decls.interner, id) }
    func IsNothing(): Bool { IsNothing(decls.interner, id) }
    func IsThis(): Bool { IsThis(decls.interner, id) }
    func IsCString(): Bool { IsCString(decls.interner, id) }
    func IsBoolean(): Bool { IsBoolean(decls.interner, id) }
    func IsRune(): Bool { IsRune(decls.interner, id) }
    func IsVoid(): Bool { IsVoid(decls.interner, id) }
    func IsInteger(): Bool { IsInteger(decls.interner, id) }
    func IsSignedInteger(): Bool { IsSignedInteger(decls.interner, id) }
    func IsUnsignedInteger(): Bool { IsUnsignedInteger(decls.interner, id) }
    func IsFloat(): Bool { IsFloat(decls.interner, id) }
    func IsNumeric(): Bool { IsNumeric(decls.interner, id) }
    func IsClassOrArray(): Bool { IsClassOrArray(decls.interner, id) }
    func IsCFunc(): Bool { IsCFunc(decls.interner, id) }
    func IsValueType(): Bool { IsValueType(decls.interner, id) }
    func IsReferenceType(): Bool { IsReferenceType(decls.interner, id) }
    func IsAny(): Bool { IsAny(decls.interner, id) }
    func IsStructArray(): Bool { IsStructArray(decls.interner, id) }
    func IsString(): Bool { IsString(decls.interner, id) }
    func IsGenericRelated(): Bool { IsGenericRelated(decls.interner, id) }
    func IsCopyable(): Bool { IsCopyable(decls.interner, id) }
    func IsPrimitive(): Bool { IsPrimitive(decls.interner, id) }
    func AsClassType(): Option<ArenaTypeRef> { if (IsClass()) { Some(this) } else { None } }
    func AsRawArrayType(): Option<ArenaTypeRef> { if (IsRawArray()) { Some(this) } else { None } }
    func AsRefType(): Option<ArenaTypeRef> { if (IsRef()) { Some(this) } else { None } }
    func AsBoxType(): Option<ArenaTypeRef> { if (IsBox()) { Some(this) } else { None } }
    func AsCustomType(): Option<ArenaTypeRef> { if (IsCustomType()) { Some(this) } else { None } }
    func AsFuncType(): Option<ArenaTypeRef> { if (IsFunc()) { Some(this) } else { None } }
    func AsVArrayType(): Option<ArenaTypeRef> { if (IsVArray()) { Some(this) } else { None } }
    func AsEnumType(): Option<ArenaTypeRef> { if (IsEnum()) { Some(this) } else { None } }
    func AsCPointerType(): Option<ArenaTypeRef> { if (IsCPointer()) { Some(this) } else { None } }
    func AsGenericType(): Option<ArenaTypeRef> { if (IsGeneric()) { Some(this) } else { None } }
    func AsNumericType(): Option<ArenaTypeRef> { if (IsNumeric()) { Some(this) } else { None } }
    func AsBuiltinType(): Option<ArenaTypeRef> { if (IsBuiltinType()) { Some(this) } else { None } }
    func HasVarArg(): Bool { (row.flags & 1) != 0 }
    func GetNumOfParams(): Int64 { Int64(row.argLen) - 1 }
    func IsEqual(other: ArenaTypeRef): Bool {
        let reader = if (decls.localTypes.isSome()) { decls } else { other.decls }
        return ArenaOptSameType(reader.interner, id, other.id)
    }
    func SatisfyCType(): Bool {
        let idx = TypeKindIndex(kind)
        return (idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_UNIT)) ||
            IsCPointer() || IsCString() || IsCFunc() || (IsStruct() && GetStructDef().row.isCStruct) ||
            (IsVArray() && GetElementType().SatisfyCType())
    }
    func GetDeclareAndExtendMethods(builder: ArenaCGDeclarations): ArrayList<ArenaFunction> {
        let methods = GetCustomTypeDef().GetMethods()
        for (ext in GetCustomTypeDef().GetExtends()) {
            let target = ext.GetExtendedType() ?? continue
            if (ArenaOptBind(builder.interner, target.id, id, HashMap<ChirTypeId, ChirTypeId>())) {
                methods.add(all: ext.GetMethods())
            }
        }
        return methods
    }
    func IsSigned(): Bool { IsSignedInteger() }
    func IsIntNative(): Bool { kind == TypeKind.TYPE_INT_NATIVE }
    func IsUIntNative(): Bool { kind == TypeKind.TYPE_UINT_NATIVE }
    func IsAutoEnv(): Bool { use.IsAutoEnv() }
    func IsAutoEnvBase(): Bool { use.IsAutoEnvBase() }
    func IsAutoEnvInstBase(): Bool { IsAutoEnvBase() && row.argLen == 0 }
    func IsAutoEnvGenericBase(): Bool { IsAutoEnvBase() && row.argLen != 0 }
    func IsModal(): Bool { row.modal != 0 }
    func IsLocalRegion(): Bool { IsModal() && !IsCopyable() }
    func IsMustLocalRegion(): Bool { row.modal == 2 && !IsCopyable() }
    func IsOption(): Bool {
        IsEnum() && GetEnumDef().GetPackageName() == "std.core" && GetEnumDef().GetIdentifier() == "Option"
    }
    func IsCType(): Bool {
        IsClass() && GetClassDef().GetPackageName() == "std.core" && GetClassDef().GetSrcCodeIdentifier() == "CType"
    }
    func GetDataType(builder: ArenaCGDeclarations): ArenaTypeRef {
        builder.TypeAt(builder.interner.WithModal(id, 0))
    }
    func GetBitness(): UInt64 {
        return match (kind) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => 8
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_FLOAT16 => 16
            case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_FLOAT32 => 32
            case _ => 64
        }
    }
    func GetIdentifier(): String { decls.Name(row.nameId) }
    func GetSrcCodeIdentifier(): String { decls.Name(UInt32(row.auxBits)) }
    func StripAllRefs(): ArenaTypeRef { decls.TypeAt(StripAllRefs(decls.interner, id)) }
    func GetBaseType(): ArenaTypeRef { GetElementType() }
    func GetElementType(): ArenaTypeRef { decls.TypeAt(decls.Argument(id, 0)) }
    func GetDims(): UInt64 { row.auxBits }
    func GetSize(): UInt64 { row.auxBits }
    func GetTypeArgs(): ArrayList<ArenaTypeRef> {
        ArrayList<ArenaTypeRef>(Int64(row.argLen), { i => GetParamType(i) })
    }
    func GetGenericArgs(): ArrayList<ArenaTypeRef> { GetTypeArgs() }
    func GetElementTypes(): ArrayList<ArenaTypeRef> { GetTypeArgs() }
    func GetParamTypes(): ArrayList<ArenaTypeRef> {
        ArrayList<ArenaTypeRef>(Int64(row.argLen) - 1, { i => GetParamType(i) })
    }
    func GetParamType(index: Int64): ArenaTypeRef { decls.TypeAt(decls.Argument(id, UInt32(index))) }
    func GetReturnType(): ArenaTypeRef { GetParamType(Int64(row.argLen) - 1) }
    func GetUpperBounds(): ArrayList<ArenaTypeRef> {
        ArrayList<ArenaTypeRef>(Int64(row.auxLen), { i => decls.TypeAt(decls.Bound(id, UInt32(i))) })
    }
    func GetCustomTypeDef(): ArenaDefinition { ArenaDefinition(decls, row.defId) }
    func GetClassDef(): ArenaDefinition { GetCustomTypeDef() }
    func GetStructDef(): ArenaDefinition { GetCustomTypeDef() }
    func GetEnumDef(): ArenaDefinition { GetCustomTypeDef() }

    func CalculateGenericTyMapping(actual: ArenaTypeRef): (Bool, HashMap<ChirTypeId, ChirTypeId>) {
        let map = HashMap<ChirTypeId, ChirTypeId>()
        return (ArenaOptBind(actual.decls.interner, id, actual.id, map), map)
    }

    func GetInstantiatedMemberTys(builder: ArenaCGDeclarations): ArrayList<ArenaTypeRef> {
        let count = GetCustomTypeDef().GetAllInstanceVarNum()
        return ArrayList<ArenaTypeRef>(count, { i =>
            builder.TypeAt(ArenaGetInstMemberTypeByPath(builder.interner, id, [UInt64(i)]))
        })
    }

    func GetSuperClassTy(builder!: Option<ArenaCGDeclarations> = None): Option<ArenaTypeRef> {
        let parent = GetClassDef().row.superClass
        if (parent == ARENA_INVALID_ID) { return None }
        let context = builder ?? decls
        return SubstituteArenaType(context.TypeAt(parent), ArenaGetInstMap(context.interner, id), context)
    }

    func GetSuperTypes(builder: ArenaCGDeclarations): ArrayList<ArenaTypeRef> {
        ArrayList<ArenaTypeRef>(ArenaParents(builder.interner, id).map({ ty => builder.TypeAt(ty) }))
    }

    func GetImplementedInterfaceTys(builder: ArenaCGDeclarations): ArrayList<ArenaTypeRef> {
        GetSuperTypes(builder).filter({ ty => ty.IsClass() && ty.GetClassDef().IsInterface() })
    }

    func GetImplementedInterfaceTysWithoutExtend(builder: ArenaCGDeclarations): ArrayList<ArenaTypeRef> {
        let map = ArenaGetInstMap(builder.interner, id)
        return GetCustomTypeDef().GetImplementedInterfaceTys().map({ ty => SubstituteArenaType(ty, map, builder) })
    }

    func GetConstructorInfos(builder: ArenaCGDeclarations): ArrayList<ArenaCtor> {
        let def = GetEnumDef().row
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..def.genericParams.len) {
            bindings[decls.types.DeclarationIdAt(def.genericParams, i)] = decls.Argument(id, i)
        }
        return ArrayList<ArenaCtor>(Int64(def.constructors.len), { i =>
            let ctor = decls.ConstructorAt(def.constructors, UInt32(i))
            let sig = ArenaOptSubstitute(builder.interner, ctor.signature, bindings)
            ArenaCtor(builder, ctor, sig)
        })
    }
}

func SubstituteArenaType(ty: ArenaTypeRef, bindings: HashMap<ChirTypeId, ChirTypeId>,
    decls: ArenaCGDeclarations): ArenaTypeRef {
    decls.TypeAt(ArenaOptSubstitute(decls.interner, ty.id, bindings))
}

func ArenaSuperTypes(ty: ArenaTypeRef, decls: ArenaCGDeclarations): ArrayList<ArenaTypeRef> {
    let result = ArrayList<ArenaTypeRef>()
    let seen = HashSet<ChirTypeId>()
    let work = ArrayList<ArenaTypeRef>([ty])
    while (!work.isEmpty()) {
        let current = work.remove(at: work.size - 1)
        for (parent in current.GetSuperTypes(decls) where seen.add(parent.id)) {
            if (parent.IsClass()) { result.add(parent) }
            work.add(parent)
        }
    }
    return result
}

func ArenaQualifiedName(ty: ArenaTypeRef): String { ty.use.Name() }
func MangleArenaType(ty: ArenaTypeRef): String { ArenaMangleType(ty.decls.interner, ty.id) }
