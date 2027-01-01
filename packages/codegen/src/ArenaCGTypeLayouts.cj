package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.sort
import cjcj::option.{ArchType, EnvironmentType, OutputMode, TripleInfo}
import cjcj::utils.{CJC_ASSERT, CJC_ASSERT_WITH_MSG}
import cjcj::mangle.DecimalToManglingNumber

private let LLVM_FUNCTION_TYPE_KIND: Int32 = 9
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

struct StructFieldOrder {
    let logicalToPhysical: Array<UInt32>
    let physicalToLogical: Array<UInt32>

    init(physicalToLogical: Array<UInt32>) {
        this.physicalToLogical = physicalToLogical
        logicalToPhysical = Array<UInt32>(physicalToLogical.size, repeat: 0u32)
        for (physical in 0..physicalToLogical.size) {
            logicalToPhysical[Int64(physicalToLogical[physical])] = UInt32(physical)
        }
    }
}

public struct ArenaCGTypeLayout {
    public let valueType: LLVMTypeRef
    public let layoutType: LLVMTypeRef
    let unionSize: Option<Int64>
    let payloadIndex: UInt32
    let enumKind: CGEnumTypeKind
    let incompleteCFunc: Bool
    let associated: Option<ArenaCGTypeUse>
    private let fieldOrder: Option<StructFieldOrder>
    public let knownSize: Option<Int64>
    public let knownAlignment: Option<Int64>
    public prop size: Int64 { get() { knownSize.getOrThrow() } }
    public prop alignment: Int64 { get() { knownAlignment.getOrThrow() } }

    init(valueType: LLVMTypeRef, layoutType: LLVMTypeRef, size: Option<Int64>, alignment: Option<Int64>,
        enumKind!: CGEnumTypeKind = CGEnumTypeKind.UNKNOWN, associated!: Option<ArenaCGTypeUse> = None,
        incompleteCFunc!: Bool = false, unionSize!: Option<Int64> = None, payloadIndex!: UInt32 = 0,
        fieldOrder!: Option<StructFieldOrder> = None) {
        this.valueType = valueType
        this.layoutType = layoutType
        this.unionSize = unionSize
        this.payloadIndex = payloadIndex
        this.enumKind = enumKind
        this.associated = associated
        this.incompleteCFunc = incompleteCFunc
        this.fieldOrder = fieldOrder
        knownSize = size
        knownAlignment = alignment
    }

    public func PhysicalFieldIndex(logical: UInt32): UInt32 {
        fieldOrder.map({ order => order.logicalToPhysical[Int64(logical)] }) ?? logical
    }

    public func LogicalFieldIndex(physical: UInt32): UInt32 {
        fieldOrder.map({ order => order.physicalToLogical[Int64(physical)] }) ?? physical
    }
}

// Owned by a single LLVM context during CodeGen. The package has finished
// editing its declarations before any target-specific layout is cached.
public class ArenaCGTypeLayouts {
    let declarations: ArenaCGDeclarations
    private let types: ChirTypeReader
    let ctx: LLVMContextHandle
    let data: LLVMTargetDataHandle
    let target: TripleInfo
    let cABI: CTargetABI
    let owner: Option<CGContext>
    private let pendingRecords = HashMap<String, String>()
    private let provisionalRecords = HashMap<String, ArenaCGTypeLayout>()
    private let activeEnums = HashSet<String>()
    private let resolving = HashSet<ChirTypeId>()
    private let slots = HashMap<ChirTypeId, ArenaCGTypeLayout>()

    public init(declarations: ArenaCGDeclarations, ctx: LLVMContextHandle, data: LLVMTargetDataHandle, target: TripleInfo,
        owner!: Option<CGContext> = None) {
        this.declarations = declarations
        types = declarations.types
        this.ctx = ctx
        this.data = data
        this.target = target
        cABI = CTargetABI(target)
        this.owner = owner
    }

    // Returns None when storage needs more than the public type/declaration rows.
    public func TryGetLayout(id: ChirTypeId): Option<ArenaCGTypeLayout> {
        if (id == ARENA_INVALID_ID) { return None }
        if (ArenaIsProvisionalId(id)) {
            let slot = ArenaProvisionalIndex(id)
            if (slot >= (declarations.localTypes.map({ pool => pool.localTypeCount }) ?? 0)) { return None }
        } else if (id >= types.TypeCount()) { return None }
        if (let Some(cached) <- slots.get(id)) { return cached }
        if (!resolving.add(id)) {
            let ty = ArenaCGTypeUse(declarations, id)
            if (ty.kind == TypeKind.TYPE_STRUCT) { return provisionalRecords.get(ty.TypeString()) }
            if (ty.kind == TypeKind.TYPE_FUNC && (ty.row.flags & 2) != 0) { return IncompleteCFunction() }
            return None
        }
        try {
            let layout = Build(ArenaCGTypeUse(declarations, id))
            if (let Some(value) <- layout && !value.valueType.isNull() && !value.incompleteCFunc) {
                slots[id] = value
            }
            return layout
        } finally { resolving.remove(id) }
    }

    func Resolve(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        if (ty.cacheable) { return TryGetLayout(ty.id) }
        return Build(ty)
    }

    private func Build(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let row = ty.row
        let kind = ty.kind
        if (row.kind > 0 && row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_VOID))) {
            let suffix = match (row.modal) {
                case 0 => ""
                case 1 => " " + ModalInfo(CHIRMode.MAYBE).ToString()
                case 2 => " " + ModalInfo(CHIRMode.MUST).ToString()
                case _ => throw IllegalArgumentException("invalid arena type modal")
            }
            let (raw, layout) = PrimitiveLLVMLayout(ctx, target.GetArchType(), kind, TypeKindName(kind) + suffix)
            let size = match (kind) {
                case TypeKind.TYPE_VOID | TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING => 0i64
                case _ => Int64(data.GetTypeStoreSize(raw))
            }
            return ArenaCGTypeLayout(raw, layout, size, max(1i64, size))
        }
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let ptr = unsafe { LLVMPointerType(byte, 0) }
        match (kind) {
            case TypeKind.TYPE_REFTYPE => return ReferenceLayout(ty, 0)
            case TypeKind.TYPE_THIS => return ArenaCGTypeLayout(LLVMNullType(), LLVMNullType(), None, None)
            case TypeKind.TYPE_GENERIC => return ArenaCGTypeLayout(ArenaCGType.GetRefType(ctx), LLVMNullType(), None, None)
            case TypeKind.TYPE_BOXTYPE => return ScalarLayout(byte)
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING =>
                return ScalarLayout(ptr, layout: NamedBody(TypeKindName(kind) + ".Type", [ptr]))
            case TypeKind.TYPE_FUNC =>
                let raw = if ((row.flags & 2) != 0) {
                    let signature = ArenaCGFunctionSignature(this, ty)
                    if (!signature.Build()) {
                        if (ty.IsDynamic()) { return ScalarLayout(ptr, layout: NamedBody("Func.Type", [ptr])) }
                        if (!pendingRecords.isEmpty()) { return IncompleteCFunction() }
                        return None
                    }
                    unsafe { LLVMPointerType(signature.LLVMType(), 0) }
                } else { ArenaCGType.GetRefType(ctx) }
                return ScalarLayout(raw, layout: NamedBody("Func.Type", [ptr]))
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_TUPLE => return RecordLayout(ty)
            case TypeKind.TYPE_VARRAY =>
                let element = Resolve(ty.Arg(0)) ?? return None
                if (element.knownSize.isNone()) { return ArenaCGTypeLayout(byte, LLVMNullType(), None, None) }
                let alignment = element.knownAlignment ?? return None
                let raw = unsafe { LLVMSelfhostArrayType64(element.valueType, row.auxBits) }
                let layout = NamedBody("VArray." + row.auxBits.toString() + ty.Arg(0).Mangle(), [raw])
                let size = data.GetTypeAllocSize(raw)
                if (size > UInt64(UInt32.Max)) { throw IllegalArgumentException("VArray layout size exceeds UInt32 range") }
                let align = max(Int64(data.GetABITypeAlignment(raw)), alignment)
                owner?.SetLLVMTypeAlignment(raw, UInt32(align))
                return ArenaCGTypeLayout(raw, layout, Int64(size), align)
            case TypeKind.TYPE_RAWARRAY =>
                let element = ty.Arg(0)
                let field = Resolve(element) ?? return None
                if (field.knownSize.isNone()) { return ArenaCGTypeLayout(byte, LLVMNullType(), None, None) }
                let refArray = unsafe { LLVMGetTypeKind(field.valueType) } == LLVM_POINTER_TYPE_KIND &&
                    unsafe { LLVMGetPointerAddressSpace(field.valueType) } == 1
                let storage = if (refArray) { ArenaCGType.GetRefType(ctx) } else { field.valueType }
                let name = if (refArray) { ARRAY_LAYOUT_PREFIX + "refArray" } else { ArrayLayoutName(ty, element) }
                let layout = NamedBody(name, [ArenaCGType.GetArrayBaseType(ctx), unsafe { LLVMArrayType(storage, 0) }])
                return ArenaCGTypeLayout(byte, layout, field.knownSize, 1)
            case TypeKind.TYPE_ENUM =>
                let key = ty.TypeString()
                if (activeEnums.contains(key)) { return None }
                activeEnums.add(key)
                try { return EnumLayout(ty) } finally { activeEnums.remove(key) }
            case _ => ()
        }
        return None
    }

    private func IncompleteCFunction(): ArenaCGTypeLayout {
        let raw = unsafe { LLVMPointerType(LLVMStructTypeInContext(ctx.raw, CPointer<LLVMTypeRef>(), 0, 0), 0) }
        return ScalarLayout(raw, incompleteCFunc: true)
    }

    func ReferenceLayout(ty: ArenaCGTypeUse, addrSpace: UInt32): Option<ArenaCGTypeLayout> {
        let base = ty.Arg(0)
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        if (base.kind == TypeKind.TYPE_CLASS || base.kind == TypeKind.TYPE_RAWARRAY || base.kind == TypeKind.TYPE_BOXTYPE) {
            let space = if (addrSpace == 0) { 1u32 } else { addrSpace }
            return ScalarLayout(unsafe { LLVMPointerType(byte, space) })
        }
        if (base.kind == TypeKind.TYPE_STRUCT && let Some(name) <- pendingRecords.get(base.TypeString())) {
            return ScalarLayout(unsafe { LLVMPointerType(GetOrCreateNamedStructType(ctx, name), addrSpace) })
        }
        let layout = Resolve(base) ?? return None
        let pointee = if (layout.valueType.isNull() || (addrSpace != 0 && layout.knownSize.isNone())) {
            byte
        } else { layout.valueType }
        return ScalarLayout(unsafe { LLVMPointerType(pointee, addrSpace) })
    }

    func ArrayLayoutName(ty: ArenaCGTypeUse, element: ArenaCGTypeUse): String {
        let dims = ty.row.auxBits
        let prefix = if (dims > 1) { "A" + DecimalToManglingNumber(dims.toString()) } else { "" }
        let base = if (element.kind == TypeKind.TYPE_REFTYPE) { element.Arg(0) } else { element }
        let name = if (base.kind == TypeKind.TYPE_ENUM && (let Some(e) <- Resolve(base)) &&
            (e.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED ||
                e.enumKind == CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED)) {
            "UInt32"
        } else { LayoutTypeName(element) }
        return ARRAY_LAYOUT_PREFIX + prefix + name
    }

    private func ScalarLayout(raw: LLVMTypeRef, layout!: LLVMTypeRef = LLVMNullType(), incompleteCFunc!: Bool = false): ArenaCGTypeLayout {
        ArenaCGTypeLayout(raw, layout, Int64(data.GetTypeAllocSize(raw)), Int64(data.GetABITypeAlignment(raw)),
            incompleteCFunc: incompleteCFunc)
    }

    private func NamedBody(name: String, fields: Array<LLVMTypeRef>, packed!: Bool = false): LLVMTypeRef {
        let layout = GetOrCreateNamedStructType(ctx, name)
        if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) { SetStructTypeBody(layout, ArrayList<LLVMTypeRef>(fields), packed: packed) }
        return layout
    }

    private func EnumLayout(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let def = types.ReadDefinition(ty.row.defId)
        let ctors = def.constructors
        var payload: Option<ArenaCGTypeUse> = None
        var payloadIndex = 0u32
        var nonempty = 0u32
        var hasRef = false
        var unionSize: Option<Int64> = Some(0)
        let android = ArenaCGType.NeedAndroidArm32AlignedEnumLayout(target)
        for (i in 0..ctors.len) {
            let sig = declarations.ConstructorAt(ctors, i).signature
            if (sig == ARENA_INVALID_ID) { return None }
            let args = types.ReadType(sig).argLen
            if (args <= 1) { continue }
            nonempty++
            if (!def.isExhaustive) { return FixedEnum(CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED) }
            var size = 0i64
            let model = ArrayList<LLVMTypeRef>()
            if (android) { model.add(unsafe { LLVMInt32TypeInContext(ctx.raw) }) }
            for (j in 0..args - 1) {
                let arg = ty.Instantiate(types.TypeArgument(sig, j))
                if (args == 2) { payload = arg; payloadIndex = i }
                if (ContainsActiveEnum(arg)) {
                    // An inline aggregate that leads back to the enum cannot
                    // also serve as the inline payload of an option-like layout.
                    if (arg.kind == TypeKind.TYPE_STRUCT || arg.kind == TypeKind.TYPE_TUPLE ||
                        arg.kind == TypeKind.TYPE_VARRAY) {
                        return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_OTHER)
                    }
                    hasRef = true
                    unionSize = None
                    continue
                }
                // A generic payload can be classified before it has a storage layout.
                let resolved = Resolve(arg)
                if (resolved.isNone() && arg.ContainsGeneric()) {
                    hasRef = true
                    unionSize = None
                    continue
                }
                let layout = resolved ?? return None
                if (let Some(n) <- layout.knownSize) { size += n } else { unionSize = None }
                hasRef = hasRef || EnumPayloadContainsRef(layout.valueType)
                if (android && unionSize.isSome()) { model.add((Resolve(arg.StripRefs()) ?? return None).valueType) }
            }
            if (let Some(n) <- unionSize) {
                if (android) { size = Int64(data.GetTypeAllocSize(LiteralStruct(ctx, model.toArray()))) - 4 }
                unionSize = Some(max(n, size))
            }
        }
        if (def.isExhaustive && ctors.len == 1 && ty.row.argLen == 0 && unionSize == Some(0i64)) {
            return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE, unionSize: unionSize)
        }
        if (nonempty == 0) {
            return FixedEnum(if (def.isExhaustive) { CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED }
                else { CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED }, unionSize: if (def.isExhaustive) { unionSize } else { None })
        }
        if (ctors.len == 2 && nonempty == 1 && let Some(arg) <- payload) {
            let base = arg.StripRefs()
            if (base.kind == TypeKind.TYPE_CLASS || base.kind == TypeKind.TYPE_RAWARRAY || base.kind == TypeKind.TYPE_BOXTYPE ||
                base.kind == TypeKind.TYPE_THIS || (base.kind == TypeKind.TYPE_ENUM && IsCommonArenaEnum(base))) {
                return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
            }
            let kind = if (arg.kind == TypeKind.TYPE_GENERIC) { CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T }
                else { CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF }
            if (unionSize.isNone()) {
                return ArenaCGTypeLayout(unsafe { LLVMInt8TypeInContext(ctx.raw) }, LLVMNullType(), None, None, enumKind: kind, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
            }
            let elem = Resolve(arg) ?? return None
            if (CanUseStructNiche(ty, def, arg, elem, payloadIndex)) {
                return ArenaCGTypeLayout(elem.valueType, elem.layoutType, elem.knownSize, elem.knownAlignment,
                    enumKind: CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE,
                    associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
            }
            let layout = NamedBody(ENUM_TYPE_PREFIX + ty.Name(), [unsafe { LLVMInt1TypeInContext(ctx.raw) }, elem.valueType])
            return ArenaCGTypeLayout(layout, layout, Int64(data.GetTypeAllocSize(layout)), Int64(data.GetABITypeAlignment(layout)),
                enumKind: kind, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
        }
        if (hasRef || ty.row.argLen != 0) { return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_OTHER, unionSize: unionSize) }
        let size = 4 + (unionSize ?? return None)
        let raw = unsafe { LLVMArrayType(LLVMInt8TypeInContext(ctx.raw), UInt32(size)) }
        return ArenaCGTypeLayout(raw, NamedBody(ENUM_TYPE_PREFIX + ty.Name(), [raw]), size, if (android) { 4 } else { 1 },
            enumKind: CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF, unionSize: unionSize)
    }

    private func CanUseStructNiche(ty: ArenaCGTypeUse, def: DefSlot, payload: ArenaCGTypeUse,
        layout: ArenaCGTypeLayout, payloadIndex: UInt32): Bool {
        // Soundness: every party that materialises this layout must evaluate the same
        // predicate on the same inputs -- static code in each unit that can name the enum,
        // generic code that reaches it through TypeInfo, runtime-instantiated TypeInfo,
        // and reflection. The runtime's enumKind2 reflection ABI reads a reference tag at
        // offset zero, and reflective invocation passes that reference instead of the
        // aggregate, so reflection must be off.
        // Generic option-like enums stay tagged, including std.core.Option<String> and
        // Option<Array<T>>: uninstantiated OPTION_LIKE_T code picks ref vs {i1, T} from
        // TypeInfoIsReference(T), and the runtime builds that tagged shape from the type
        // template, so a static niche layout would be misread once it reaches generic
        // code. Supporting it needs a unit-independent gate, a niche branch in both
        // OPTION_LIKE_T access paths, and runtime template instantiation that agrees.
        // Output mode, reflection and package identity are per-unit inputs, so the enum
        // must also be invisible outside this executable package. Internal enums follow
        // the same exclusions as CanReorderStructFields.
        let context = owner ?? return false
        let options = context.GetCompileOptions()
        if (!options.disableReflection || options.outputMode != OutputMode.EXECUTABLE || ty.row.argLen != 0 ||
            def.genericDecl != ARENA_INVALID_ID || def.genericParams.len != 0 ||
            declarations.Name(def.packageName) != declarations.GetName()) {
            return false
        }
        let hasAttr = { attr: Attribute => ArenaDeclAttr(def.attrBits, def.attrHigh, attr) }
        let isPrivate = hasAttr(Attribute.PRIVATE)
        if (!(isPrivate || hasAttr(Attribute.INTERNAL)) || hasAttr(Attribute.PUBLIC) ||
            hasAttr(Attribute.PROTECTED) || hasAttr(Attribute.IMPORTED) ||
            hasAttr(Attribute.NON_RECOMPILE) || hasAttr(Attribute.NO_REFLECT_INFO)) {
            return false
        }
        if (!isPrivate && (options.enIncrementalCompilation || context.GetCGPkgContext().IsIncrementEnabled() ||
            options.exportForTest || hasAttr(Attribute.GENERIC) || hasAttr(Attribute.GENERIC_INSTANTIATED) ||
            hasAttr(Attribute.FOREIGN) || hasAttr(Attribute.COMPILER_ADD))) {
            return false
        }
        let ctorName = declarations.Name(declarations.ConstructorAt(def.constructors, payloadIndex).name)
        return ctorName != "None" && !ctorName.startsWith("N\$_") && HasNonNullRefAtStart(payload, layout)
    }

    private func HasNonNullRefAtStart(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout): Bool {
        if (ty.kind != TypeKind.TYPE_STRUCT || layout.knownSize.isNone() ||
            ty.ContainsGeneric() || layout.incompleteCFunc) {
            return false
        }
        let def = types.ReadDefinition(ty.row.defId)
        if (def.isCStruct || def.isPacked) { return false }
        let members = ty.Fields()
        for (i in 0..members.size) {
            let physical = layout.PhysicalFieldIndex(UInt32(i))
            if (data.GetOffsetOfElement(layout.valueType, physical) != 0u64) { continue }
            let member = members[i]
            if (member.ContainsGeneric()) { continue }
            let field = Resolve(member) ?? return false
            if (member.kind == TypeKind.TYPE_STRUCT && HasNonNullRefAtStart(member, field)) {
                return true
            }
            if (member.kind != TypeKind.TYPE_REFTYPE || unsafe { LLVMGetTypeKind(field.valueType) } != LLVM_POINTER_TYPE_KIND ||
                unsafe { LLVMGetPointerAddressSpace(field.valueType) } != 1u32) { continue }
            let base = member.Arg(0)
            if (base.kind == TypeKind.TYPE_RAWARRAY) { return true }
            if (base.kind == TypeKind.TYPE_CLASS) {
                let cls = types.ReadDefinition(base.row.defId)
                return !ArenaDeclAttr(cls.attrBits, cls.attrHigh, Attribute.JAVA_FOREIGN) &&
                    !ArenaDeclAttr(cls.attrBits, cls.attrHigh, Attribute.JAVA_EXPORT) &&
                    !ArenaDeclAttr(cls.attrBits, cls.attrHigh, Attribute.OBJ_C_FOREIGN) &&
                    !ArenaDeclAttr(cls.attrBits, cls.attrHigh, Attribute.OBJ_C_EXPORT)
            }
        }
        return false
    }

    private func CanReorderStructFields(ty: ArenaCGTypeUse, def: DefSlot): Bool {
        if (ty.kind != TypeKind.TYPE_STRUCT || def.isCStruct || def.isPacked || def.hasAlignment ||
            ty.row.argLen != 0 || def.genericDecl != ARENA_INVALID_ID || def.genericParams.len != 0 ||
            declarations.Name(def.packageName) != declarations.GetName()) { return false }
        let context = owner ?? return false
        let options = context.GetCompileOptions()
        // Layout is a package-wide decision across all LLVM shards. Reusable
        // packages and builds that can reuse an old definition keep their ABI.
        if (!options.disableReflection || options.outputMode != OutputMode.EXECUTABLE ||
            options.enIncrementalCompilation || context.GetCGPkgContext().IsIncrementEnabled() ||
            options.exportForTest) { return false }
        let hasAttr = { attr: Attribute => ArenaDeclAttr(def.attrBits, def.attrHigh, attr) }
        return (hasAttr(Attribute.PRIVATE) || hasAttr(Attribute.INTERNAL)) &&
            !hasAttr(Attribute.PUBLIC) && !hasAttr(Attribute.PROTECTED) &&
            !hasAttr(Attribute.IMPORTED) && !hasAttr(Attribute.NON_RECOMPILE) &&
            !hasAttr(Attribute.GENERIC) && !hasAttr(Attribute.GENERIC_INSTANTIATED) &&
            !hasAttr(Attribute.FOREIGN) && !hasAttr(Attribute.JAVA_FOREIGN) &&
            !hasAttr(Attribute.JAVA_EXPORT) && !hasAttr(Attribute.OBJ_C_FOREIGN) &&
            !hasAttr(Attribute.OBJ_C_EXPORT) && !hasAttr(Attribute.COMPILER_ADD)
    }

    private func TryReorderStructFields(ty: ArenaCGTypeUse, fields: ArrayList<LLVMTypeRef>):
        Option<StructFieldOrder> {
        let alignments = Array<UInt32>(fields.size, { i => data.GetABITypeAlignment(fields[i]) })
        let physicalToLogical = Array<UInt32>(fields.size, { i => UInt32(i) })
        sort(physicalToLogical, by: { left: UInt32, right: UInt32 =>
            let leftAlign = alignments[Int64(left)]
            let rightAlign = alignments[Int64(right)]
            if (leftAlign != rightAlign) { rightAlign.compare(leftAlign) } else { left.compare(right) }
        })
        let original = LiteralStruct(ctx, fields.toArray())
        let reordered = LiteralStruct(ctx, Array<LLVMTypeRef>(fields.size, { i => fields[Int64(physicalToLogical[i])] }))
        let originalSize = Int64(data.GetTypeAllocSize(original))
        let reorderedSize = Int64(data.GetTypeAllocSize(reordered))
        if (reorderedSize >= originalSize) { return None }
        let order = StructFieldOrder(physicalToLogical)
        // A more strictly aligned field can displace an existing offset-zero
        // reference. Keep the original layout if an option could use that niche.
        let alignment = Int64(data.GetABITypeAlignment(original))
        if (HasNonNullRefAtStart(ty, ArenaCGTypeLayout(original, original, originalSize, alignment)) &&
            !HasNonNullRefAtStart(ty, ArenaCGTypeLayout(reordered, reordered, reorderedSize, alignment,
                fieldOrder: order))) { return None }
        return Some(order)
    }

    private func ContainsActiveEnum(ty: ArenaCGTypeUse): Bool {
        ContainsActiveEnum(ty, HashSet<ChirTypeId>())
    }

    private func ContainsActiveEnum(ty: ArenaCGTypeUse, visiting: HashSet<ChirTypeId>): Bool {
        if (ty.kind == TypeKind.TYPE_ENUM && activeEnums.contains(ty.TypeString())) { return true }
        // These pointers do not require a layout for their target. Following
        // the target would turn a finite inline payload into a boxed enum.
        if (ty.kind == TypeKind.TYPE_CPOINTER || ty.kind == TypeKind.TYPE_BOXTYPE) { return false }
        if (ty.kind == TypeKind.TYPE_REFTYPE) {
            let base = ty.Arg(0)
            if (base.kind == TypeKind.TYPE_CLASS || base.kind == TypeKind.TYPE_RAWARRAY ||
                base.kind == TypeKind.TYPE_BOXTYPE) { return false }
            return ContainsActiveEnum(base, visiting)
        }
        if (ty.kind == TypeKind.TYPE_STRUCT) {
            if (pendingRecords.contains(ty.TypeString())) { return true }
            if (!visiting.add(ty.id)) { return false }
            try {
                for (field in ty.Fields()) {
                    if (ContainsActiveEnum(field, visiting)) { return true }
                }
            } finally { visiting.remove(ty.id) }
            return false
        }
        for (i in 0..ty.row.argLen) {
            if (ContainsActiveEnum(ty.Arg(i), visiting)) { return true }
        }
        return false
    }

    private func IsCommonArenaEnum(ty: ArenaCGTypeUse): Bool {
        if (ContainsActiveEnum(ty)) { return true }
        let layout = Resolve(ty) ?? return false
        return layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER || layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED
    }

    private func FixedEnum(kind: CGEnumTypeKind, associated!: Option<ArenaCGTypeUse> = None,
        unionSize!: Option<Int64> = None, payloadIndex!: UInt32 = 0): ArenaCGTypeLayout {
        let (raw, layout) = FixedEnumLayout(ctx, kind).getOrThrow()
        return ArenaCGTypeLayout(raw, layout, Int64(data.GetTypeAllocSize(raw)), Int64(data.GetABITypeAlignment(raw)),
            enumKind: kind, associated: associated, unionSize: unionSize, payloadIndex: payloadIndex)
    }

    private func LayoutTypeName(ty: ArenaCGTypeUse): String {
        if (ty.row.defId != ARENA_INVALID_ID) {
            let source = types.ReadDefinition(ty.row.defId).typeId
            if (source != ARENA_INVALID_ID && (source != ty.id || ty.bindings.isSome()) &&
                (let Some(layout) <- TryGetLayout(source)) && layout.knownSize.isSome()) {
                return ArenaCGTypeUse(declarations, source).Name()
            }
        }
        return ty.Name()
    }

    private func RecordLayout(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let fields = ArrayList<LLVMTypeRef>()
        let tuple = ty.kind == TypeKind.TYPE_TUPLE
        let isClass = ty.kind == TypeKind.TYPE_CLASS
        let def = if (tuple) { DefSlot() } else { types.ReadDefinition(ty.row.defId) }
        if (isClass && declarations.pkg.IsAutoEnvClass(ty.row.defId)) {
            if (ty.row.argLen == 0 && ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) {
                return TryGetLayout(def.superClass)
            }
            let pointer = unsafe { LLVMPointerType(byte, 0) }
            fields.add(pointer)
            fields.add(pointer)
        }
        let members = if (tuple) { ArrayList<ArenaCGTypeUse>(Int64(ty.row.argLen), { i => ty.Arg(UInt32(i)) }) }
            else { ty.Fields() }
        let qualified = LayoutTypeName(ty)
        let name = if (tuple) { qualified } else if (isClass) { GetClassObjLayoutName(qualified) }
            else { STRUCT_TYPE_PREFIX + qualified }
        // A reference can point back to an incomplete identified record.
        // Size is queried only after the containing body is installed.
        let key = ty.TypeString()
        let record = ty.kind == TypeKind.TYPE_STRUCT
        if (record) { pendingRecords[key] = name }
        try { return FinishRecord(ty, def, fields, members, name) }
        finally { if (record) { pendingRecords.remove(key); provisionalRecords.remove(key) } }
    }

    private func FinishRecord(ty: ArenaCGTypeUse, def: DefSlot, fields: ArrayList<LLVMTypeRef>,
        members: ArrayList<ArenaCGTypeUse>, name: String): Option<ArenaCGTypeLayout> {
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let callbacks = ArrayList<Int64>()
        for (member in members) {
            let field = Resolve(member) ?? return None
            if (field.knownSize.isNone()) { return ArenaCGTypeLayout(byte, LLVMNullType(), None, None) }
            if (ty.kind == TypeKind.TYPE_STRUCT && field.incompleteCFunc) {
                callbacks.add(fields.size)
            }
            fields.add(if (ty.kind == TypeKind.TYPE_STRUCT) {
                AlignedStructFieldType(ctx, data, field.valueType, field.knownAlignment)
            } else { field.valueType })
        }
        let fieldOrder: Option<StructFieldOrder> =
            if (fields.size >= 3 && callbacks.isEmpty() && CanReorderStructFields(ty, def) &&
                !members.any({ member => member.IsDynamic() })) {
                TryReorderStructFields(ty, fields)
            } else { None }
        if (def.hasAlignment) { AppendStructAlignmentPadding(ctx, data, fields, def.isPacked, def.alignment) }
        let body = if (let Some(order) <- fieldOrder) {
            Array<LLVMTypeRef>(fields.size, { physical => fields[Int64(order.physicalToLogical[physical])] })
        } else { fields.toArray() }
        let layout = NamedBody(name, body, packed: def.isPacked)
        let align = max(Int64(data.GetABITypeAlignment(layout)), if (def.hasAlignment) { def.alignment } else { 1i64 })
        if (def.hasAlignment) { owner?.SetLLVMTypeAlignment(layout, UInt32(align)) }
        let result = ArenaCGTypeLayout(if (ty.kind == TypeKind.TYPE_CLASS) { byte } else { layout }, layout,
            Int64(AlignedUpTo(data.GetTypeAllocSize(layout), UInt64(align))), align, fieldOrder: fieldOrder)
        if (!callbacks.isEmpty()) {
            provisionalRecords[ty.TypeString()] = result
            var changed = false
            for (i in callbacks) {
                let callback = (Resolve(members[i]) ?? return None).valueType
                if (callback.toUIntNative() != fields[i].toUIntNative()) { fields[i] = callback; changed = true }
            }
            if (changed) { SetStructTypeBody(layout, fields, packed: def.isPacked) }
        }
        return result
    }
}

public class AssociatedNonRefLayout {
    public let offsets: ArrayList<UInt32> = ArrayList<UInt32>()
    public var size: UInt32 = 0u32
    public var align: UInt32 = 1u32

    public init() {}
}

public enum CGEnumTypeKind {
    | UNKNOWN
    | NON_EXHAUSTIVE_UNASSOCIATED
    | NON_EXHAUSTIVE_ASSOCIATED
    | EXHAUSTIVE_ZERO_SIZE
    | EXHAUSTIVE_UNASSOCIATED
    | EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF
    | EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF
    | EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE
    | EXHAUSTIVE_ASSOCIATED_NONREF
    | EXHAUSTIVE_OTHER
    | EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T
}

private func CGEnumTypeKindIndex(kind: CGEnumTypeKind): Int64 {
    return match (kind) {
        case CGEnumTypeKind.UNKNOWN => 0
        case CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED => 1
        case CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED => 2
        case CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE => 3
        case CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED => 4
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF => 5
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF => 6
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF => 7
        case CGEnumTypeKind.EXHAUSTIVE_OTHER => 8
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T => 9
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE => 10
    }
}

extend CGEnumTypeKind <: Equatable<CGEnumTypeKind> {
    public operator func ==(right: CGEnumTypeKind): Bool {
        return CGEnumTypeKindIndex(this) == CGEnumTypeKindIndex(right)
    }

    public operator func !=(right: CGEnumTypeKind): Bool {
        return !(this == right)
    }
}

// An immutable view of one interned type in the module's LLVM context.
// The calling convention can override the address space of a reference
// without changing its CHIR identity or the shared default layout.
public struct ArenaCGType {
    private let cgMod: CGModule
    public let id: ChirTypeId
    public let layout: ArenaCGTypeLayout
    private let addrSpace: UInt32

    init(cgMod: CGModule, id: ChirTypeId, layout: ArenaCGTypeLayout, addrSpace: UInt32) {
        this.cgMod = cgMod
        this.id = id
        this.layout = layout
        this.addrSpace = addrSpace
    }

    private prop decls: ArenaCGDeclarations { get() { cgMod.GetArenaTypeLayouts().declarations } }
    public prop kind: TypeKind { get() { decls.TypeRow(id).typeKind } }
    func GetCGModule(): CGModule { cgMod }
    public func GetOriginal(): ArenaTypeRef { cgMod.BodyType(id) }
    public func GetLLVMType(): LLVMTypeRef { layout.valueType }
    public func GetLayoutType(): LLVMTypeRef { layout.layoutType }
    public func GetSize(): Option<Int64> { layout.knownSize }
    public func GetAlign(): Option<Int64> { layout.knownAlignment }
    public func GetAddrSpace(): UInt32 { addrSpace }
    public func GetEnumKind(): CGEnumTypeKind { layout.enumKind }
    public func GetUnionSize(): Option<Int64> { layout.unionSize }
    public func GetAssociatedPayloadIndex(): UInt32 { layout.payloadIndex }
    public func IsConcrete(): Bool { decls.TypeRow(id).argLen == 0 && !IsDynamicGI() }
    public func IsStaticGI(): Bool { decls.TypeRow(id).argLen != 0 && !IsDynamicGI() }
    public func IsDynamicGI(): Bool { decls.IsDynamic(id) }

    func IsDynamicStruct(): Bool { kind == TypeKind.TYPE_STRUCT && IsDynamicGI() }
    func IsStaticStruct(): Bool { kind == TypeKind.TYPE_STRUCT && IsStaticGI() }
    func IsDynamicClass(): Bool { kind == TypeKind.TYPE_CLASS && IsDynamicGI() }
    func IsStaticClass(): Bool { kind == TypeKind.TYPE_CLASS && IsStaticGI() }
    func IsDynamicStructRef(): Bool {
        kind == TypeKind.TYPE_REFTYPE && decls.TypeRow(decls.Argument(id, 0)).typeKind == TypeKind.TYPE_STRUCT && IsDynamicGI()
    }
    func IsDynamicClassRef(): Bool {
        kind == TypeKind.TYPE_REFTYPE && decls.TypeRow(decls.Argument(id, 0)).typeKind == TypeKind.TYPE_CLASS && IsDynamicGI()
    }

    public func GetTypeInfo(): LLVMValueRef {
        if (kind == TypeKind.TYPE_THIS || kind == TypeKind.TYPE_REFTYPE) {
            throw IllegalArgumentException("typeinfo is not valid for " + ArenaCGTypeUse(decls, id).TypeString())
        }
        if (cgMod.GetCGContext().GetCompileOptions().freestanding) {
            return unsafe { LLVMConstNull(ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())) }
        }
        return cgMod.GetArenaLLVMDeclarations().RequestTypeInfo(id)
    }

    public func GetTypeTemplate(): LLVMValueRef {
        if (cgMod.GetCGContext().GetCompileOptions().freestanding) {
            return unsafe { LLVMConstNull(LLVMPointerType(ArenaCGType.GetOrCreateTypeTemplateType(cgMod.GetLLVMContext()), 0)) }
        }
        return cgMod.GetArenaLLVMDeclarations().RequestTypeTemplate(id)
    }

    private func HasLLVMKind(expected: Int32): Bool {
        !layout.valueType.isNull() && unsafe { LLVMGetTypeKind(layout.valueType) } == expected
    }

    public func IsPointerType(addrSpace!: UInt32 = 0): Bool {
        kind == TypeKind.TYPE_REFTYPE || (kind != TypeKind.TYPE_FUNC && HasLLVMKind(LLVM_POINTER_TYPE_KIND) &&
            unsafe { LLVMGetPointerAddressSpace(layout.valueType) } == addrSpace)
    }

    public func IsStructType(): Bool { HasLLVMKind(LLVM_STRUCT_TYPE_KIND) }
    public func IsVArrayType(): Bool { HasLLVMKind(LLVM_ARRAY_TYPE_KIND) }
    public func IsRefType(): Bool {
        HasLLVMKind(LLVM_POINTER_TYPE_KIND) && unsafe { LLVMGetPointerAddressSpace(layout.valueType) } == 1
    }

    private func PointsTo(expected: Int32): Bool {
        IsPointerType() && (GetPointeeCGType().map({ ty => ty.HasLLVMKind(expected) }) ?? false)
    }

    public func IsStructPtrType(): Bool { PointsTo(LLVM_STRUCT_TYPE_KIND) }
    public func IsVArrayPtrType(): Bool { PointsTo(LLVM_ARRAY_TYPE_KIND) }
    public func IsFuncPtrType(): Bool { PointsTo(LLVM_FUNCTION_TYPE_KIND) }

    public func IsLoadablePtrType(): Bool {
        if (!IsPointerType()) { return false }
        if (kind == TypeKind.TYPE_CPOINTER || kind == TypeKind.TYPE_CSTRING) { return IsLoadableCPointer() }
        if (IsRefType()) { return false }
        let pointee = GetPointeeCGType() ?? return false
        return !pointee.HasLLVMKind(LLVM_FUNCTION_TYPE_KIND) && !pointee.IsStructType() && !pointee.IsVArrayType()
    }

    public func IsLoadableCPointer(): Bool {
        IsPointerType() && (GetPointeeCGType().map({ ty => ty.IsPointerType() }) ?? false)
    }

    public func IsReference(): Bool {
        let row = decls.TypeRow(id)
        if (row.typeKind == TypeKind.TYPE_GENERIC) {
            for (i in 0..row.auxLen) {
                if (cgMod.ResolveType(decls.Bound(id, i)).IsReference()) { return true }
            }
        }
        let base = if (row.typeKind == TypeKind.TYPE_REFTYPE) { decls.TypeRow(decls.Argument(id, 0)).typeKind }
            else { row.typeKind }
        return base == TypeKind.TYPE_CLASS || base == TypeKind.TYPE_RAWARRAY || base == TypeKind.TYPE_BOXTYPE ||
            IsCommonEnum()
    }

    public func StripRefs(): ArenaCGType {
        var base = id
        while (decls.TypeRow(base).typeKind == TypeKind.TYPE_REFTYPE) { base = decls.Argument(base, 0) }
        return if (base == id) { this } else { cgMod.ResolveType(base) }
    }

    public func IsTrivial(): Bool {
        layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED ||
            layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED
    }

    public func IsCommonEnum(): Bool {
        layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED || layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER
    }

    public func IsOptionLike(): Bool {
        IsOptionLikeRef() || IsOptionLikeNonRef() || IsOptionLikeStructNiche() || IsOptionLikeT()
    }
    public func IsOptionLikeNonRef(): Bool { layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF }
    public func IsOptionLikeRef(): Bool { layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF }
    public func IsOptionLikeStructNiche(): Bool {
        layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE
    }
    public func IsOptionLikeT(): Bool { layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T }
    public func IsZeroSizeEnum(): Bool { layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE }
    public func IsAllAssociatedValuesAreNonRef(): Bool { layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF }
    public func HasPackedEnumConstructors(): Bool {
        IsAllAssociatedValuesAreNonRef() && !NeedAndroidArm32AlignedEnumLayout(cgMod.GetCGContext().GetCompileOptions().target)
    }

    public func IsAntiOptionLike(): Bool { GetAssociatedPayloadIndex() == 1 }

    public func PassByReference(): Bool {
        IsOptionLikeNonRef() || IsOptionLikeStructNiche() || IsOptionLikeT() ||
            IsZeroSizeEnum() || IsAllAssociatedValuesAreNonRef()
    }

    public func GetAssociatedValueTypeOfOptionLike(): Option<ArenaTypeRef> {
        layout.associated.map({ payload => payload.BodyType(cgMod) })
    }

    public func GetPointeeCGType(): Option<ArenaCGType> {
        match (kind) {
            case TypeKind.TYPE_GENERIC => return this
            case TypeKind.TYPE_REFTYPE | TypeKind.TYPE_RAWARRAY | TypeKind.TYPE_VARRAY | TypeKind.TYPE_BOXTYPE =>
                return cgMod.ResolveType(decls.Argument(id, 0))
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING =>
                return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetInt8Ty())
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_TUPLE | TypeKind.TYPE_ENUM =>
                let fields = GetContainedTypes()
                if (!fields.isEmpty()) { return fields[0] }
            case _ => ()
        }
        return None
    }

    public func GetContainedTypes(): ArrayList<ArenaCGType> {
        let fields = ArrayList<ArenaCGType>()
        let ctx = cgMod.GetCGContext().declarations
        match (kind) {
            case TypeKind.TYPE_TUPLE =>
                for (i in 0..decls.TypeRow(id).argLen) { fields.add(cgMod.ResolveType(decls.Argument(id, i))) }
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS =>
                let ty = ArenaCGTypeUse(decls, id)
                if (ty.IsAutoEnv()) {
                    let pointer = cgMod.GetArenaCGType(ctx.GetCPointerTy(ctx.GetInt8Ty()))
                    fields.add(pointer)
                    fields.add(pointer)
                }
                for (field in ty.Fields()) { fields.add(field.Resolve(cgMod)) }
            case TypeKind.TYPE_ENUM =>
                if (IsCommonEnum()) { fields.add(cgMod.GetArenaCGType(ctx.GetInt32Ty())) }
                if (IsOptionLikeNonRef()) { fields.add(cgMod.GetArenaCGType(ctx.GetBoolTy())) }
                if (IsOptionLikeNonRef() || IsOptionLikeRef() || IsOptionLikeStructNiche()) {
                    fields.add(layout.associated.getOrThrow().Resolve(cgMod))
                }
            case TypeKind.TYPE_GENERIC => ()
            case _ => if (let Some(element) <- GetPointeeCGType()) { fields.add(element) }
        }
        return fields
    }

    public func TryGetContainedTypeAt(index: UInt64): Option<ArenaCGType> {
        if (kind == TypeKind.TYPE_TUPLE) {
            if (index >= UInt64(decls.TypeRow(id).argLen)) { return None }
            return Some(cgMod.ResolveType(decls.Argument(id, UInt32(index))))
        }
        if (kind == TypeKind.TYPE_STRUCT) {
            let row = decls.TypeRow(id)
            let def = decls.types.ReadDefinition(row.defId)
            if (def.superClass == ARENA_INVALID_ID && row.argLen == 0 && row.modal == 0 &&
                !decls.pkg.IsAutoEnvClass(row.defId)) {
                if (index >= UInt64(def.members.len)) { return None }
                return Some(cgMod.ResolveType(decls.MemberAt(def.members, UInt32(index)).typeId))
            }
        }
        let fields = GetContainedTypes()
        let idx = Int64(index)
        return if (idx >= 0 && idx < fields.size) { Some(fields[idx]) } else { None }
    }

    public func GetContainedTypeAt(index: UInt64): ArenaCGType {
        return TryGetContainedTypeAt(index).getOrThrow()
    }

    public static func GetOrCreateEnumCtorLayoutType(cgModule: CGModule, enumTy: ArenaTypeRef,
        ctorIndex: Int64, paramTypes: ArrayList<ArenaTypeRef>): LLVMTypeRef {
        let cgEnumType = cgModule.GetArenaCGType(enumTy)
        if (cgEnumType.IsOptionLikeStructNiche()) { return cgEnumType.GetLayoutType() }
        var className = enumTy.GetEnumDef().GetPackageName() + ":" +
            enumTy.use.QualifiedIdentifier(enumTy.GetEnumDef().row) + ":" + ctorIndex.toString()
        if (!enumTy.GetTypeArgs().isEmpty()) {
            className += "<" + String.join(enumTy.GetTypeArgs().toArray().map({ ty => ty.use.Name() }), delimiter: ",") + ">"
        }
        let layoutName = GetClassObjLayoutName(className)
        var enumCtorLayoutType = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
            enumCtorLayoutType = unsafe { LLVMGetTypeByName2(cgModule.GetLLVMContext().raw, nameCString.value) }
        }
        if (!enumCtorLayoutType.isNull()) {
            return enumCtorLayoutType
        }
        let fieldTypes = ArrayList<ArenaTypeRef>()
        fieldTypes.add(if (cgEnumType.IsOptionLike()) {
            cgModule.GetCGContext().declarations.GetBoolTy()
        } else {
            cgModule.GetCGContext().declarations.GetInt32Ty()
        })
        for (paramType in paramTypes) {
            fieldTypes.add(paramType)
        }
        return GetLLVMStructType(cgModule, fieldTypes, layoutName, packed: cgEnumType.HasPackedEnumConstructors())
    }

    public static func GetUnitType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString(UNIT_TYPE_STR) }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (!result.isNull()) {
                return result
            }
            result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
        }
        let fields = ArrayList<LLVMTypeRef>()
        SetStructTypeBody(result, fields)
        return result
    }

    public static func GetRefType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMPointerType(LLVMInt8TypeInContext(context.raw), 1u32) }
    }

    public static func GetLandingPadType(context: LLVMContextHandle): LLVMTypeRef {
        return unsafe { LLVMTokenTypeInContext(context.raw) }
    }

    public static func GetArrayBaseType(cgCtx: CGContext): LLVMTypeRef {
        return GetArrayBaseType(cgCtx.GetLLVMContext())
    }

    static func GetArrayBaseType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        var created = false
        try (nameCString = unsafe { LibC.mallocCString("ArrayBase") }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (result.isNull()) {
                result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
                created = true
            }
        }
        if (created) {
            let body = ArrayList<LLVMTypeRef>(Array<LLVMTypeRef>(ArrayBaseFields.ARRAY_BASE_FIELDS_NUM,
                { _: Int64 => LLVMNullType() }))
            // ArrayBase is the length in the payload, not the object header.
            CJC_ASSERT(RuntimeLayout.ArrayLengthSize == 8u64)
            body[ArrayBaseFields.ARRAY_BASE_ARRAY_LEN] = unsafe { LLVMInt64TypeInContext(context.raw) }
            SetStructTypeBody(result, body)
        }
        return result
    }

    public static func GetBitMapType(context: LLVMContextHandle): LLVMTypeRef {
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString("BitMap") }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
            if (!result.isNull()) {
                return result
            }
            result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
        }
        let body = ArrayList<LLVMTypeRef>()
        body.add(unsafe { LLVMInt32TypeInContext(context.raw) })
        body.add(unsafe { LLVMArrayType(LLVMInt8TypeInContext(context.raw), 0u32) })
        SetStructTypeBody(result, body)
        return result
    }

    public static func GetCodeGenFunctionType(_: LLVMContextHandle, retType: LLVMTypeRef): LLVMTypeRef {
        return unsafe { LLVMFunctionType(retType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }

    public static func GetCodeGenFunctionType(_: LLVMContextHandle, retType: LLVMTypeRef,
        paramTypes: ArrayList<LLVMTypeRef>, variadic!: Bool = false): LLVMTypeRef {
        if (paramTypes.isEmpty()) {
            return unsafe { LLVMFunctionType(retType, CPointer<LLVMTypeRef>(), 0u32, if (variadic) { 1 } else { 0 }) }
        }
        var result = LLVMNullType()
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < paramTypes.size) {
                unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
                idx++
            }
            result = unsafe { LLVMFunctionType(retType, paramPtr.value, UInt32(paramTypes.size), if (variadic) { 1 } else { 0 }) }
        }
        return result
    }

    public static func GetRefTypeOf(chirBuilder: ArenaCGDeclarations, typeOfCHIR: ArenaTypeRef): ArenaTypeRef {
        return chirBuilder.GetRefTy(typeOfCHIR)
    }

    public static func GetRefTypeOfCHIRInt8(chirBuilder: ArenaCGDeclarations): ArenaTypeRef {
        return GetRefTypeOf(chirBuilder, chirBuilder.GetInt8Ty())
    }

    public static func GetInt64CGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetInt64Ty())
    }

    public static func GetUInt32CGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetUInt32Ty())
    }

    public static func GetUnitCGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetUnitTy())
    }

    public static func GetNothingCGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetNothingType())
    }

    public static func GetZeroSizedCGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetZeroSizedTy())
    }

    public static func GetCStringCGType(cgMod: CGModule): ArenaCGType {
        return cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetCStringTy())
    }

    public static func GetNameOfTypeInfoGV(chirType: ArenaTypeRef): String {
        return ArenaQualifiedName(chirType) + ".ti"
    }

    public static func GetNameOfTypeTemplateGV(chirType: ArenaTypeRef): String {
        return chirType.use.TypeTemplateName()
    }

    public static func NeedAndroidArm32AlignedEnumLayout(target: TripleInfo): Bool {
        return target.arch == ArchType.ARM32 && target.env == EnvironmentType.ANDROID
    }

    public static func GetAndroidArm32AssociatedNonRefLayoutType(cgMod: CGModule,
        fieldTypes: ArrayList<ArenaTypeRef>): LLVMTypeRef {
        if (fieldTypes.isEmpty()) {
            return unsafe { LLVMStructTypeInContext(cgMod.GetLLVMContext().raw, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        let llvmFieldTypes = ArrayList<LLVMTypeRef>()
        for (fieldType in fieldTypes) {
            llvmFieldTypes.add(cgMod.GetArenaCGType(DeRef(fieldType)).GetLLVMType())
        }
        var result = LLVMNullType()
        try (typePtr = LibC.malloc<LLVMTypeRef>(count: llvmFieldTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < llvmFieldTypes.size) {
                unsafe { (typePtr.value + idx).write(llvmFieldTypes[idx]) }
                idx++
            }
            result = unsafe {
                LLVMStructTypeInContext(cgMod.GetLLVMContext().raw, typePtr.value, UInt32(llvmFieldTypes.size), 0)
            }
        }
        return result
    }

    public static func ComputeAssociatedNonRefLayout(cgMod: CGModule,
        fieldTypes: ArrayList<ArenaTypeRef>): AssociatedNonRefLayout {
        return if (ArenaCGType.NeedAndroidArm32AlignedEnumLayout(cgMod.GetCGContext().GetCompileOptions().target)) {
            ComputeAndroidArm32StructAssociatedNonRefLayout(cgMod, fieldTypes)
        } else {
            ComputeDefaultAssociatedNonRefLayout(cgMod, fieldTypes)
        }
    }

    private static func ComputeDefaultAssociatedNonRefLayout(cgMod: CGModule,
        fieldTypes: ArrayList<ArenaTypeRef>): AssociatedNonRefLayout {
        let resultLayout = AssociatedNonRefLayout()
        var currentOffset: UInt32 = 0u32
        for (fieldType in fieldTypes) {
            resultLayout.offsets.add(currentOffset)
            let fieldCGType = cgMod.GetArenaCGType(DeRef(fieldType))
            let fieldSize = fieldCGType.GetSize()
            CJC_ASSERT(fieldSize.isSome())
            currentOffset += UInt32(fieldSize.getOrThrow())
        }
        resultLayout.size = currentOffset
        resultLayout.align = 1u32
        return resultLayout
    }

    private static func ComputeAndroidArm32StructAssociatedNonRefLayout(cgMod: CGModule,
        fieldTypes: ArrayList<ArenaTypeRef>): AssociatedNonRefLayout {
        let resultLayout = AssociatedNonRefLayout()
        let modelLayoutType = ArenaCGType.GetAndroidArm32AssociatedNonRefLayoutType(cgMod, fieldTypes)
        resultLayout.size = UInt32(cgMod.GetTypeSize(modelLayoutType))
        resultLayout.align = cgMod.GetABITypeAlignment(modelLayoutType)
        var idx: Int64 = 0
        while (idx < fieldTypes.size) {
            resultLayout.offsets.add(UInt32(cgMod.GetOffsetOfElement(modelLayoutType, UInt32(idx))))
            idx++
        }
        return resultLayout
    }

    public static func GenerateArrayLayoutTypeInfo(cgCtx: CGContext, layoutName: String,
        elementType: LLVMTypeRef): LLVMTypeRef {
        let result = GetOrCreateNamedStructType(cgCtx.GetLLVMContext(), layoutName)
        if (unsafe { LLVMIsOpaqueStruct(result) } != 0) {
            let body = ArrayList<LLVMTypeRef>()
            body.add(ArenaCGType.GetArrayBaseType(cgCtx))
            body.add(unsafe { LLVMArrayType(elementType, 0u32) })
            SetStructTypeBody(result, body)
        }
        return result
    }

    public static func GenerateArrayLayoutType(cgMod: CGModule, ty: ArenaTypeRef): LLVMTypeRef {
        let array = cgMod.GetArenaCGType(ty)
        if (!array.GetLayoutType().isNull()) { return array.GetLayoutType() }

        // Generic copy and initialization need a payload prefix even though
        // the unsized array has no fixed layout for debug information.
        let layouts = cgMod.GetArenaTypeLayouts()
        let use = ArenaCGTypeUse(layouts.declarations, array.id)
        let element = use.Arg(0)
        let storage = layouts.Resolve(element).getOrThrow().valueType
        let raw = if (storage.isNull()) { unsafe { LLVMInt8TypeInContext(layouts.ctx.raw) } } else { storage }
        return GenerateArrayLayoutTypeInfo(cgMod.GetCGContext(), layouts.ArrayLayoutName(use, element), raw)
    }
}

extend ArenaCGTypeUse {
    // Substituted members can be views over a declaration row. Intern the
    // specialized arguments only when a body consumer needs a standalone ID.
    func Resolve(mod: CGModule): ArenaCGType {
        if (cacheable) { return mod.ResolveType(id) }
        return mod.GetArenaCGType(BodyType(mod))
    }

    func BodyType(mod: CGModule): ArenaTypeRef {
        if (cacheable) { return mod.BodyType(id) }
        let args = Array<ChirTypeId>(Int64(row.argLen), { i => Arg(UInt32(i)).BodyType(mod).id })
        return mod.BodyType(mod.GetCGContext().declarations.interner.ResolveOptType(row, args))
    }
}

func EnumPayloadContainsRef(llvmTy: LLVMTypeRef): Bool {
    if (llvmTy.isNull()) {
        return false
    }
    let kind = unsafe { LLVMGetTypeKind(llvmTy) }
    if (kind == LLVM_POINTER_TYPE_KIND) {
        return unsafe { LLVMGetPointerAddressSpace(llvmTy) } == 1u32
    }
    if (kind == LLVM_ARRAY_TYPE_KIND) {
        return unsafe { LLVMGetArrayLength(llvmTy) } != 0u32 &&
            EnumPayloadContainsRef(unsafe { LLVMGetElementType(llvmTy) })
    }
    if (kind == LLVM_STRUCT_TYPE_KIND) {
        let elementCount = unsafe { LLVMCountStructElementTypes(llvmTy) }
        if (elementCount == 0u32) {
            return false
        }
        var result = false
        try (elementPtr = LibC.malloc<LLVMTypeRef>(count: Int64(elementCount)).asResource()) {
            unsafe { LLVMGetStructElementTypes(llvmTy, elementPtr.value) }
            var idx: Int64 = 0
            while (idx < Int64(elementCount)) {
                if (EnumPayloadContainsRef(unsafe { (elementPtr.value + idx).read() })) {
                    result = true
                    break
                }
                idx++
            }
        }
        return result
    }
    return false
}

// These representations are shared by every enum of the same storage kind.
func FixedEnumLayout(ctx: LLVMContextHandle, kind: CGEnumTypeKind): Option<(LLVMTypeRef, LLVMTypeRef)> {
    var name = ""
    var raw = LLVMNullType()
    match (kind) {
        case CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED | CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED =>
            name = "Trivial"
            raw = unsafe { LLVMInt32TypeInContext(ctx.raw) }
        case CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_OTHER =>
            name = "Common"
            raw = ArenaCGType.GetRefType(ctx)
        case CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE => name = "Empty"
        case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF =>
            name = "OptionLike.Ref"
            raw = ArenaCGType.GetRefType(ctx)
        case _ => return None
    }
    let layoutName = ENUM_TYPE_PREFIX + name
    var layout = LLVMNullType()
    try (cName = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
        layout = unsafe { LLVMGetTypeByName2(ctx.raw, cName.value) }
        if (layout.isNull()) {
            layout = unsafe { LLVMStructCreateNamed(ctx.raw, cName.value) }
            let fields = ArrayList<LLVMTypeRef>()
            if (!raw.isNull()) { fields.add(raw) }
            if (kind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF) {
                fields.add(unsafe { LLVMArrayType(LLVMInt8TypeInContext(ctx.raw), 0u32) })
            }
            SetStructTypeBody(layout, fields)
        }
    }
    return (if (raw.isNull()) { layout } else { raw }, layout)
}

func PrimitiveLLVMLayout(llvmCtx: LLVMContextHandle, archType: ArchType, kind: TypeKind,
    typeName: String): (LLVMTypeRef, LLVMTypeRef) {
    let context = llvmCtx.raw
    var generated = LLVMNullType()
    match (kind) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 =>
            generated = unsafe { LLVMInt8TypeInContext(context) }
        case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 =>
            generated = unsafe { LLVMInt16TypeInContext(context) }
        case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_RUNE =>
            generated = unsafe { LLVMInt32TypeInContext(context) }
        case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 =>
            generated = unsafe { LLVMInt64TypeInContext(context) }
        case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE =>
            if (archType == ArchType.X86_64 || archType == ArchType.AARCH64 || archType == ArchType.ARM64) {
                generated = unsafe { LLVMInt64TypeInContext(context) }
            } else if ((archType == ArchType.ARM32 || archType == ArchType.WASM32)) {
                generated = unsafe { LLVMInt32TypeInContext(context) }
            } else {
                CJC_ASSERT_WITH_MSG(false, "Unsupported ArchType.")
                return (LLVMNullType(), LLVMNullType())
            }
        case TypeKind.TYPE_FLOAT16 =>
            generated = unsafe { LLVMHalfTypeInContext(context) }
        case TypeKind.TYPE_FLOAT32 =>
            generated = unsafe { LLVMFloatTypeInContext(context) }
        case TypeKind.TYPE_FLOAT64 =>
            generated = unsafe { LLVMDoubleTypeInContext(context) }
        case TypeKind.TYPE_BOOLEAN =>
            generated = unsafe { LLVMInt1TypeInContext(context) }
        case TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING =>
            generated = ArenaCGType.GetUnitType(llvmCtx)
        case TypeKind.TYPE_VOID =>
            generated = unsafe { LLVMVoidTypeInContext(context) }
            return (generated, ArenaCGType.GetUnitType(llvmCtx))
        case _ =>
            CJC_ASSERT_WITH_MSG(false, "Should not reach here: unsupported chir type")
            return (LLVMNullType(), LLVMNullType())
    }
    let layoutName = typeName + ".Type"
    var layout = LLVMNullType()
    try (layoutNameCString = unsafe { LibC.mallocCString(layoutName) }.asResource()) {
        layout = unsafe { LLVMGetTypeByName2(context, layoutNameCString.value) }
        if (layout.isNull()) {
            layout = unsafe { LLVMStructCreateNamed(context, layoutNameCString.value) }
            let body = ArrayList<LLVMTypeRef>()
            if (kind != TypeKind.TYPE_UNIT) {
                body.add(generated)
            }
            SetStructTypeBody(layout, body)
        }
    }
    return (generated, layout)
}

func AppendStructAlignmentPadding(ctx: LLVMContextHandle, data: LLVMTargetDataHandle, fieldsToPad: ArrayList<LLVMTypeRef>,
    packed: Bool, alignment: Int64): Unit {
    var temporary = LLVMNullType()
    try (fields = LibC.malloc<LLVMTypeRef>(count: fieldsToPad.size).asResource()) {
        for (idx in 0..fieldsToPad.size) {
            unsafe { (fields.value + idx).write(fieldsToPad[idx]) }
        }
        temporary = unsafe { LLVMStructTypeInContext(ctx.raw, fields.value,
            UInt32(fieldsToPad.size), if (packed) { 1 } else { 0 }) }
    }
    let size = data.GetTypeAllocSize(temporary)
    let padding = AlignedUpTo(size, UInt64(alignment)) - size
    if (padding != 0) {
        fieldsToPad.add(unsafe { LLVMArrayType(LLVMInt8TypeInContext(ctx.raw), UInt32(padding)) })
    }
}

func AlignedStructFieldType(ctx: LLVMContextHandle, data: LLVMTargetDataHandle, fieldType: LLVMTypeRef,
    fieldAlign: Option<Int64>): LLVMTypeRef {
    let alignment = UInt64(fieldAlign ?? return fieldType)
    if (alignment <= UInt64(data.GetABITypeAlignment(fieldType))) {
        return fieldType
    }
    // Keep one LLVM field per source field. The zero-length member imposes
    // alignment without changing the address or representation of its value.
    let byteType = unsafe { LLVMInt8TypeInContext(ctx.raw) }
    let alignedType = unsafe { LLVMVectorType(byteType, UInt32(alignment)) }
    let alignmentMember = unsafe { LLVMArrayType(alignedType, 0u32) }
    var result = LLVMNullType()
    try (fields = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
        unsafe {
            fields.value.write(fieldType)
            (fields.value + 1).write(alignmentMember)
            result = LLVMStructTypeInContext(ctx.raw, fields.value, 2u32, 0)
        }
    }
    return result
}

public func GetLLVMStructType(cgMod: CGModule, elementTypes: ArrayList<ArenaTypeRef>, name: String,
    packed!: Bool = false): LLVMTypeRef {
    let llvmCtx = cgMod.GetLLVMContext()
    var layoutType = LLVMNullType()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        layoutType = unsafe { LLVMGetTypeByName2(llvmCtx.raw, nameCString.value) }
    }
    if (!layoutType.isNull() && unsafe { LLVMIsOpaqueStruct(layoutType) } == 0) {
        return layoutType
    }
    if (layoutType.isNull()) {
        layoutType = GetOrCreateNamedStructType(llvmCtx, name)
    }
    let elemTypes = ArrayList<LLVMTypeRef>()
    for (elemType in elementTypes) {
        elemTypes.add(cgMod.GetArenaCGType(elemType).GetLLVMType())
    }
    SetStructTypeBody(layoutType, elemTypes, packed: packed)
    return layoutType
}
