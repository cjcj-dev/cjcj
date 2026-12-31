package cjcj::codegen

import cjcj::chir.*


func GetExecutableArenaBody(pkg: ChirArenaPackage, fn: ArenaFunction): Option<ChirFuncArena> {
    let id = fn.id
    if (!fn.row.defined) { return None }
    let body = pkg.GetBody(id) ?? return None
    if (body.RootGroup() == ARENA_INVALID_ID) { return None }
    return Some(body)
}

// A function's LLVM mappings live exactly as long as its frozen body is being emitted.
class ArenaEmitState {
    let reader: ChirBodyReader
    let function: ArenaFunction
    let symbols: ArenaCGDeclarations
    let mappedValues: Array<Option<CGValue>>
    let mappedBlocks: Array<Option<LLVMBasicBlockRef>>
    var homes: Option<HomePlan> = None
    var prepForVirtualCallBB = LLVMNullBasicBlock()
    private var lastPackedLocation: UInt64 = 0
    private var lastLocation = INVALID_LOCATION
    private var valuesToLoad: Option<Array<Option<(LLVMTypeRef, LLVMValueRef)>>> = None
    private var boxedValuesToLoad: Option<Array<Option<(LLVMTypeRef, LLVMValueRef)>>> = None

    init(reader: ChirBodyReader, function: ArenaFunction, symbols: ArenaCGDeclarations) {
        this.reader = reader
        this.function = function
        this.symbols = symbols
        mappedValues = Array<Option<CGValue>>(Int64(reader.ValueCount()), repeat: None)
        mappedBlocks = Array<Option<LLVMBasicBlockRef>>(Int64(reader.BlockCount()), repeat: None)
    }

    public prop hasLandingPad: Bool { get() {
        for (i in 0..reader.BlockCount()) {
            let block = reader.ReadBlock(i)
            if (block.group != ARENA_INVALID_ID && (block.flags & ARENA_LANDING_PAD) != 0) { return true }
        }
        return false
    } }
    public prop hasValuesToLoad: Bool { get() { valuesToLoad.isSome() } }
    public prop hasBoxedValuesToLoad: Bool { get() { boxedValuesToLoad.isSome() } }

    func Location(packed: UInt64): DebugLocation {
        if (packed == lastPackedLocation) { return lastLocation }
        lastLocation = reader.DecodeLocation(packed)
        lastPackedLocation = packed
        return lastLocation
    }

    func ExpressionAt(id: ExprId): ArenaExpr { ArenaExpr(this, id) }
    func ValueAt(id: ValId): ArenaVal { ArenaVal(this, id) }

    func SetValueToLoad(index: Int64, slot: (LLVMTypeRef, LLVMValueRef)): Unit {
        if (let Some(existing) <- valuesToLoad) {
            existing[index] = Some(slot)
            return
        }
        let created = Array<Option<(LLVMTypeRef, LLVMValueRef)>>(mappedValues.size, repeat: None)
        created[index] = Some(slot)
        valuesToLoad = Some(created)
    }
    func ValueToLoad(index: Int64): Option<(LLVMTypeRef, LLVMValueRef)> {
        if (let Some(existing) <- valuesToLoad) { return existing[index] }
        return None
    }
    func SetBoxedValueToLoad(index: Int64, slot: (LLVMTypeRef, LLVMValueRef)): Unit {
        if (let Some(existing) <- boxedValuesToLoad) {
            existing[index] = Some(slot)
            return
        }
        let created = Array<Option<(LLVMTypeRef, LLVMValueRef)>>(mappedValues.size, repeat: None)
        created[index] = Some(slot)
        boxedValuesToLoad = Some(created)
    }
    func BoxedValueToLoad(index: Int64): Option<(LLVMTypeRef, LLVMValueRef)> {
        if (let Some(existing) <- boxedValuesToLoad) { return existing[index] }
        return None
    }
    func Root(): GroupSlot { reader.ReadGroup(reader.RootGroup()) }

    func ParameterAt(index: Int64): ArenaVal {
        let row = Root()
        return ValueAt(reader.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), UInt32(index)))
    }

    func ReturnValue(): Option<ArenaVal> {
        let id = Root().returnValue
        if (id == ARENA_INVALID_ID) { return None }
        return ValueAt(id)
    }
}

func ArenaCodeGenString(reader: ChirBodyReader, id: StrId): String {
    if (id == ARENA_INVALID_ID) { return "" }
    return reader.Types().ReadString(id)
}
