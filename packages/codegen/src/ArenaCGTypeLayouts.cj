package cjcj::codegen

import std.collection.ArrayList
import cjcj::chir.*
import cjcj::option.TripleInfo

public struct ArenaCGTypeLayout {
    public let valueType: LLVMTypeRef
    public let layoutType: LLVMTypeRef
    public let size: Int64
    public let alignment: Int64

    init(valueType: LLVMTypeRef, layoutType: LLVMTypeRef, size: Int64, alignment: Int64) {
        this.valueType = valueType
        this.layoutType = layoutType
        this.size = size
        this.alignment = alignment
    }
}

private let primitiveKinds = [TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32,
    TypeKind.TYPE_INT64, TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16, TypeKind.TYPE_UINT32,
    TypeKind.TYPE_UINT64, TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT32,
    TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE, TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING,
    TypeKind.TYPE_VOID]

// Owned by a single LLVM context during CodeGen. The package has finished
// editing its declarations before any target-specific layout is cached.
public class ArenaCGTypeLayouts {
    private let declarations: ArenaCGDeclarations
    private let types: ChirTypeReader
    private let ctx: LLVMContextHandle
    private let data: LLVMTargetDataHandle
    private let target: TripleInfo
    private var resolving: Array<Bool>
    private var slots: Array<Option<ArenaCGTypeLayout>>

    public init(declarations: ArenaCGDeclarations, ctx: LLVMContextHandle, data: LLVMTargetDataHandle, target: TripleInfo) {
        this.declarations = declarations
        types = declarations.types
        this.ctx = ctx
        this.data = data
        this.target = target
        resolving = Array<Bool>(Int64(types.TypeCount()), repeat: false)
        slots = Array<Option<ArenaCGTypeLayout>>(Int64(types.TypeCount()), repeat: None)
    }

    // Returns None when storage needs more than the public type/declaration rows.
    public func TryGetLayout(id: ChirTypeId): Option<ArenaCGTypeLayout> {
        let index = Int64(id)
        if (index >= slots.size) {
            let count = Int64(types.TypeCount())
            if (index >= count) { return None }
            let expanded = Array<Option<ArenaCGTypeLayout>>(count, repeat: None)
            slots.copyTo(expanded)
            slots = expanded
            let active = Array<Bool>(count, repeat: false)
            resolving.copyTo(active)
            resolving = active
        }
        if (let Some(cached) <- slots[index]) { return cached }
        let row = types.ReadType(id)
        if (resolving[index]) { return None }
        resolving[index] = true
        try {
            let layout = Build(id, row)
            slots[index] = layout
            return layout
        } finally { resolving[index] = false }
    }

    private func Build(id: ChirTypeId, row: TypeSlot): Option<ArenaCGTypeLayout> {
        if (row.kind > 0 && Int64(row.kind) < primitiveKinds.size) {
            let kind = primitiveKinds[Int64(row.kind)]
            let suffix = match (row.modal) {
                case 0 => ""
                case 1 => " " + ModalInfo(CHIRMode.MAYBE).ToString()
                case 2 => " " + ModalInfo(CHIRMode.MUST).ToString()
                case _ => throw IllegalArgumentException("invalid arena type modal")
            }
            let (raw, layout) = PrimitiveLLVMLayout(ctx, target.GetArchType(), kind, TypeKindName(kind) + suffix)
            // CHIR native integers carry 64-bit numeric bitness even on 32-bit targets.
            let size = match (kind) {
                case TypeKind.TYPE_VOID | TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING => 0i64
                case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE => 8i64
                case _ => Int64(data.GetTypeStoreSize(raw))
            }
            return ArenaCGTypeLayout(raw, layout, size, max(1i64, size))
        }
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            let base = types.ReadType(types.TypeArgument(id, 0))
            if (base.kind == UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) ||
                base.kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY)) ||
                base.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) {
                let raw = CGType.GetRefType(ctx)
                return ArenaCGTypeLayout(raw, LLVMNullType(), Int64(data.GetTypeAllocSize(raw)),
                    Int64(data.GetABITypeAlignment(raw)))
            }
        }
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT)) && row.argLen == 0 && row.modal == 0) {
            let def = types.ReadDefinition(row.defId)
            if (def.typeId == id && def.genericParams.len == 0) { return StructLayout(def) }
        }
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM)) && row.argLen == 0) {
            let def = types.ReadDefinition(row.defId)
            if (def.genericParams.len == 0) { return EnumLayout(def) }
        }
        return None
    }

    private func NamedBody(name: String, fields: Array<LLVMTypeRef>): LLVMTypeRef {
        let layout = GetOrCreateNamedStructType(ctx, name)
        if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) { SetStructTypeBody(layout, ArrayList<LLVMTypeRef>(fields)) }
        return layout
    }

    private func EnumLayout(def: DefSlot): Option<ArenaCGTypeLayout> {
        let ctors = def.constructors
        var optionLayout: Option<ArenaCGTypeLayout> = None
        var nonempty = 0u32
        var hasRef = false
        var unionSize = 0i64
        var optionArg = ARENA_INVALID_ID
        for (i in 0..ctors.len) {
            let sig = declarations.ConstructorAt(ctors, i).signature
            if (sig == ARENA_INVALID_ID) { return None }
            let args = types.ReadType(sig).argLen
            if (args <= 1) { continue }
            nonempty++
            if (!def.isExhaustive) { return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_OTHER) }
            var ctorSize = 0i64
            for (j in 0..args - 1) {
                let arg = types.TypeArgument(sig, j)
                let layout = TryGetLayout(arg) ?? return None
                if (args == 2) { optionLayout = layout }
                ctorSize += layout.size
                hasRef = hasRef || EnumPayloadContainsRef(layout.valueType)
                optionArg = arg
            }
            unionSize = max(unionSize, ctorSize)
        }
        if (def.isExhaustive && ctors.len == 1 && unionSize == 0) {
            return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE)
        }
        if (nonempty == 0) {
            return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED)
        }
        if (ctors.len == 2 && nonempty == 1 && let Some(payload) <- optionLayout) {
            var base = optionArg
            while (types.ReadType(base).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
                base = types.TypeArgument(base, 0)
            }
            let baseKind = types.ReadType(base).kind
            if (baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM)) || baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                return None
            }
            if (baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) || baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY)) ||
                baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) {
                return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF)
            }
            let name = QualifiedName(def) ?? return None
            let layout = NamedBody(ENUM_TYPE_PREFIX + name, [unsafe { LLVMInt1TypeInContext(ctx.raw) }, payload.valueType])
            return ArenaCGTypeLayout(layout, layout, Int64(data.GetTypeAllocSize(layout)), Int64(data.GetABITypeAlignment(layout)))
        }
        if (hasRef) { return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_OTHER) }
        if (CGEnumType.NeedAndroidArm32AlignedEnumLayout(target)) { return None }
        let name = QualifiedName(def) ?? return None
        let size = 4 + unionSize
        let raw = unsafe { LLVMArrayType(LLVMInt8TypeInContext(ctx.raw), UInt32(size)) }
        return ArenaCGTypeLayout(raw, NamedBody(ENUM_TYPE_PREFIX + name, [raw]), size, 1)
    }

    private func FixedEnum(kind: CGEnumTypeKind): ArenaCGTypeLayout {
        let (raw, layout) = FixedEnumLayout(ctx, kind).getOrThrow()
        return ArenaCGTypeLayout(raw, layout, Int64(data.GetTypeAllocSize(raw)), Int64(data.GetABITypeAlignment(raw)))
    }

    private func QualifiedName(def: DefSlot): Option<String> {
        var name = declarations.Name(def.sourceName)
        if (name.isEmpty()) {
            name = declarations.Name(def.name)
            if (name.startsWith("_") || name.startsWith("@")) { name = name[1..] }
        } else if ((def.attrBits & (1u64 << UInt64(AttributeIndex(Attribute.PRIVATE)))) != 0) {
            // LinkTypeInfo controls the qualified name of private declarations.
            return None
        }
        let owner = if (def.genericDecl == ARENA_INVALID_ID) { def } else { types.ReadDefinition(def.genericDecl) }
        var pkg = declarations.Name(owner.packageName)
        if (let Some(i) <- pkg.indexOf("::")) { pkg = pkg[0..i] + "/" + pkg[i + 2..] }
        return pkg + ":" + name
    }

    private func StructLayout(def: DefSlot): Option<ArenaCGTypeLayout> {
        let qualifiedName = QualifiedName(def) ?? return None
        let fields = ArrayList<LLVMTypeRef>()
        for (i in 0..def.members.len) {
            let field = TryGetLayout(declarations.MemberAt(def.members, i).typeId) ?? return None
            fields.add(AlignedStructFieldType(ctx, data, field.valueType, field.alignment))
        }
        if (def.hasAlignment) { AppendStructAlignmentPadding(ctx, data, fields, def.isPacked, def.alignment) }
        let layout = GetOrCreateNamedStructType(ctx, STRUCT_TYPE_PREFIX + qualifiedName)
        if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) { SetStructTypeBody(layout, fields, packed: def.isPacked) }
        let align = max(Int64(data.GetABITypeAlignment(layout)), if (def.hasAlignment) { def.alignment } else { 1i64 })
        let size = Int64(AlignedUpTo(data.GetTypeAllocSize(layout), UInt64(align)))
        return ArenaCGTypeLayout(layout, layout, size, align)
    }
}
