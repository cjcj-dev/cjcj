package cjcj::chir

import std.collection.*

// Linkage enum ordinals. PackageFormat.fbs:135-141; PackageFormat_generated.h:411-419.
const CHIRFB_LINKAGE_WEAK_ODR: Int16 = 0
const CHIRFB_LINKAGE_EXTERNAL: Int16 = 1
const CHIRFB_LINKAGE_INTERNAL: Int16 = 2
const CHIRFB_LINKAGE_LINKONCE_ODR: Int16 = 3
const CHIRFB_LINKAGE_EXTERNAL_WEAK: Int16 = 4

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

// IntrinsicKind enum ordinals. PackageFormat.fbs:591-1028; PackageFormat_generated.h:1106-1471.
const CHIRFB_INTRINSIC_KIND_FILL_IN_STACK_TRACE: UInt16 = 24u16
const CHIRFB_INTRINSIC_KIND_EXCLUSIVE_SCOPE: UInt16 = 361u16
const CHIRFB_INTRINSIC_KIND_CANONICALIZE_STRING_BACKING: UInt16 = 362u16
const CHIRFB_INTRINSIC_KIND_REGISTER_FINALIZER: UInt16 = 367u16
const CHIRFB_INTRINSIC_KIND_PTR_FROM_ADDR: UInt16 = 386u16
const CHIRFB_INTRINSIC_KIND_MAX: UInt16 = 386u16

// A package directory gives independent session ID spaces an explicit wire order.
// Include a body-less arena for an imported function and its declared parameters.
public class ChirArenaWirePackage {
    public let name: String
    public let types: ChirTypeArena
    public let functions: Array<ChirFuncArena>
    public let globals: Array<GlobalId>
    public let definitions: Array<DefId>
    public let moduleAsm: Array<String>
    public let moduleAsmSymbols: Array<String>
    public let initFunc: FuncId
    public let literalInit: FuncId
    public let access: UInt8
    public let path: String
    public let phase: UInt8

    var metadata = WireMetadata()

    public func EnumConstructorAnnoInfo(id: UInt32): AnnoInfo {
        if (let Some(extra) <- metadata.ctors.get(id)) { return metadata.Anno(types, extra) }
        return types.DecodeEnumConstructorAnnoInfo(id)
    }

    public init(name: String, types: ChirTypeArena, functions: Array<ChirFuncArena>,
        globals!: Array<GlobalId> = [], definitions!: Array<DefId> = [],
        moduleAsm!: Array<String> = [], moduleAsmSymbols!: Array<String> = [],
        initFunc!: FuncId = types.PackageInitFuncId(), literalInit!: FuncId = types.PackageLiteralInitFuncId(),
        access!: UInt8 = 0, phase!: UInt8 = ToCHIRPhaseIndex(ToCHIRPhase.RAW), path!: String = "") {
        this.name = name
        this.types = types
        this.functions = functions
        this.globals = globals
        this.definitions = definitions
        this.moduleAsm = moduleAsm
        this.moduleAsmSymbols = moduleAsmSymbols
        this.initFunc = initFunc
        this.literalInit = literalInit
        this.access = access
        this.phase = phase
        this.path = path
    }
}

// CR01 carries producer metadata beyond the arena editor's instruction schema.
// These optional package-owned rows contain only scalar IDs and spans. The
// decoder releases the input buffer before returning the package.
struct WireDeclExtra {
    var loc: UInt64 = 0
    var factory: StrId = ARENA_INVALID_ID
    var instances = ArenaSpan()
    var features = ArenaSpan()
    var annotations = ArenaSpan()
    var localCounter: UInt64 = 0
    var blockCounter: UInt64 = 0
    var groupCounter: UInt64 = 0
    var originalName: StrId = ARENA_INVALID_ID
    var originalSig: ChirTypeId = ARENA_INVALID_ID
    var originalGenerics = ArenaSpan()
    var hostFunc: FuncId = ARENA_INVALID_ID
    var hostParam: ValId = ARENA_INVALID_ID
    // None allows every site. A present empty list allows none.
    var annotationTargets: Option<ArenaSpan> = None
    var annotationFlag = false

    func IsEmpty(): Bool {
        loc == 0 && factory == ARENA_INVALID_ID && instances.len == 0 && features.len == 0 &&
            annotations.len == 0 && localCounter == 0 && blockCounter == 0 && groupCounter == 0 &&
            originalName == ARENA_INVALID_ID && originalSig == ARENA_INVALID_ID && originalGenerics.len == 0 &&
            hostFunc == ARENA_INVALID_ID && hostParam == ARENA_INVALID_ID && annotationTargets.isNone() && !annotationFlag
    }
}

struct WireAnnoInstance {
    var name: StrId = ARENA_INVALID_ID
    var args = ArenaSpan()
    var loc: UInt64 = 0
}

struct WireParameter {
    let typeId: ChirTypeId
    let attrBits: UInt64
    let attrHigh: UInt64
    let name: StrId
    let sourceName: StrId
    let loc: UInt64
    let annotations: ArenaSpan

    init(typeId: ChirTypeId, name: StrId, sourceName: StrId, loc: UInt64,
        attrBits!: UInt64 = ArenaAttr(Attribute.READONLY), attrHigh!: UInt64 = 0, annotations!: ArenaSpan = ArenaSpan()) {
        this.typeId = typeId
        this.attrBits = attrBits
        this.attrHigh = attrHigh
        this.name = name
        this.sourceName = sourceName
        this.loc = loc
        this.annotations = annotations
    }

    init(types: ChirTypeArena, body: ChirBodyReader, param: ValId, metadata: WireMetadata) {
        typeId = body.ReadValue(param).typeId
        let (low, high) = body.ValueAttributes(param)
        attrBits = low
        attrHigh = high
        let (identifier, sourceIdentifier) = body.ValueNames(param)
        name = identifier
        sourceName = sourceIdentifier
        loc = types.EncodeFunctionLocation(body.DecodeLocation(body.ValueLocation(param)))
        let span = body.ValueAnnotations(param)
        annotations = metadata.annotations.Append(Array<ArenaAnnotationSlot>(Int64(span.len), { i =>
            let entry = body.ReadAnnotation(span, UInt32(i))
            let bits = if (entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) {
                types.EncodeFunctionLocation(body.DecodeLocation(entry.bits))
            } else if (entry.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                let ids = ArenaSpan.Unpack(entry.bits)
                types.StoreDeclarationIds(Array<GlobalId>(Int64(ids.len), { j => body.IdAt(ids, UInt32(j)) })).Pack()
            } else { entry.bits }
            ArenaAnnotationSlot(entry.kind, bits, present: entry.present)
        }))
    }
}

class WireMetadata {
    // Public import/export APIs preserve the entire CR01 directory. The frontend
    // can omit declaration snapshots when it only projects CodeGen handles.
    var captureWire = true
    // An explicit empty vector can clear assembly. Older CR01 producers omit the field.
    var hasModuleAsm = false
    var hasModuleAsmSymbols = false
    let funcs = HashMap<FuncId, WireDeclExtra>()
    let globals = HashMap<GlobalId, WireDeclExtra>()
    let defs = HashMap<DefId, WireDeclExtra>()
    let members = HashMap<UInt32, WireDeclExtra>()
    let params = HashMap<UInt64, WireDeclExtra>()
    let declarationParams = HashMap<FuncId, Array<WireParameter>>()
    let ctors = HashMap<UInt32, WireDeclExtra>()
    let predecessorOrder = HashMap<UInt64, Array<BlockId>>()
    // CR01 stores the local value's own Base.loc independently of its defining expression.
    let localLocations = HashMap<UInt64, UInt64>()
    var instances = ArenaBuffer<WireAnnoInstance>(WireAnnoInstance())
    var annotations = ArenaBuffer<ArenaAnnotationSlot>(ArenaAnnotationSlot(0, 0))

    func Clone(): WireMetadata {
        let copy = WireMetadata()
        copy.captureWire = captureWire
        copy.hasModuleAsm = hasModuleAsm
        copy.hasModuleAsmSymbols = hasModuleAsmSymbols
        for ((k, v) in funcs) { copy.funcs[k] = v }
        for ((k, v) in globals) { copy.globals[k] = v }
        for ((k, v) in defs) { copy.defs[k] = v }
        for ((k, v) in members) { copy.members[k] = v }
        for ((k, v) in params) { copy.params[k] = v }
        for ((k, v) in declarationParams) { copy.declarationParams[k] = v.clone() }
        for ((k, v) in ctors) { copy.ctors[k] = v }
        for ((k, v) in predecessorOrder) { copy.predecessorOrder[k] = v.clone() }
        for ((k, v) in localLocations) { copy.localLocations[k] = v }
        copy.instances = instances.Clone()
        copy.annotations = annotations.Clone()
        return copy
    }

    func Anno(types: ChirTypeArena, extra: WireDeclExtra): AnnoInfo {
        let list = ArrayList<CustomAnnoInstance>()
        for (i in 0..extra.instances.len) {
            let row = instances[ArenaSpanIndex(extra.instances, i, instances.size)]
            let args = WireList<String>(row.args.len, { j => types.ReadString(types.DeclarationIdAt(row.args, j)) })
            list.add(CustomAnnoInstance(types.ReadString(row.name), args, types.DecodeFunctionLocation(row.loc)))
        }
        return AnnoInfo(if (extra.factory == ARENA_INVALID_ID) { "none" } else { types.ReadString(extra.factory) }, list)
    }
}

let arenaFastNativeHighBit = 1u64 << UInt64(AttributeIndex(Attribute.FAST_NATIVE) % 64)

func WireList<T>(count: UInt32, get: (UInt32) -> T): ArrayList<T> {
    return ArrayList<T>(Array<T>(Int64(count), { i => get(UInt32(i)) }))
}
