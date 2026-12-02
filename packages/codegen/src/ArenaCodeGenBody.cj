package cjcj::codegen

import std.collection.*
import cjcj::chir.*

func GetExecutableArenaBody(pkg: ChirArenaPackage, fn: Function): Option<ChirFuncArena> {
    let id = pkg.FindFunctionId(fn) ?? return None
    let body = pkg.GetBody(id) ?? return None
    if (body.RootGroup() == ARENA_INVALID_ID) { return None }
    return Some(body)
}

// The typed operands are scoped to this emission. Existing LLVM lowering
// helpers use them for ABI queries, source diagnostics and opcode-specific
// operations. None of the adapters is registered with the CHIR context.
class ArenaCodeGenBody {
    let reader: ChirBodyReader
    let function: Function
    let hasLandingPad: Bool
    let symbols: ArenaCodeGenSymbols
    private let groups: Array<BlockGroup>
    private let blocks: Array<Block>
    private let values: Array<Option<Value>>
    private let expressions: Array<Option<Expression>>
    private let valueIds = HashMap<Int64, Int64>()
    private let blockIds = HashMap<Int64, Int64>()
    let mappedValues: Array<Option<CGValue>>
    let mappedBlocks: Array<Option<LLVMBasicBlockRef>>
    let valuesToLoad: Array<Option<(LLVMTypeRef, LLVMValueRef)>>
    let boxedValuesToLoad: Array<Option<(LLVMTypeRef, LLVMValueRef)>>

    init(reader: ChirBodyReader, function: Function, symbols: ArenaCodeGenSymbols) {
        this.reader = reader
        this.function = function
        this.symbols = symbols
        groups = Array<BlockGroup>(Int64(reader.GroupCount()), { i =>
            let (name, _) = reader.ValueNames(reader.ReadGroup(UInt32(i)).value)
            BlockGroup(ArenaCodeGenString(reader, name))
        })
        blocks = Array<Block>(Int64(reader.BlockCount()), { i =>
            let (name, _) = reader.ValueNames(reader.ReadBlock(UInt32(i)).value)
            Block(ArenaCodeGenString(reader, name), None)
        })
        values = Array<Option<Value>>(Int64(reader.ValueCount()), { _ => None })
        expressions = Array<Option<Expression>>(Int64(reader.ExprCount()), { _ => None })
        mappedValues = Array<Option<CGValue>>(values.size, { _ => None })
        mappedBlocks = Array<Option<LLVMBasicBlockRef>>(blocks.size, { _ => None })
        valuesToLoad = Array<Option<(LLVMTypeRef, LLVMValueRef)>>(values.size, { _ => None })
        boxedValuesToLoad = Array<Option<(LLVMTypeRef, LLVMValueRef)>>(values.size, { _ => None })

        var foundLandingPad = false
        for (i in 0..blocks.size) {
            blockIds[blocks[i].nodeId] = i
            let id = UInt32(i)
            if ((reader.ReadBlock(id).flags & ARENA_LANDING_PAD) != 0) {
                foundLandingPad = true
                let catches = reader.CatchTypes(id)
                let types = ArrayList<ClassType>(Int64(catches.len))
                for (j in 0..Int64(catches.len)) {
                    types.add((symbols.TypeAt(reader.IdAt(catches, UInt32(j))) as ClassType).getOrThrow())
                }
                blocks[i].SetExceptions(types)
            }
        }
        hasLandingPad = foundLandingPad

        groups[Int64(reader.RootGroup())].SetOwnerFunc(function)
        for (i in 0..groups.size) {
            let row = reader.ReadGroup(UInt32(i))
            let group = groups[i]
            for (j in 0..Int64(row.blockLen)) {
                group.AddBlock(BlockAt(reader.IdAt(ArenaSpan(start: row.blockStart, len: row.blockLen), UInt32(j))))
            }
            group.SetEntryBlock(if (row.entry == ARENA_INVALID_ID) { None } else { Some(BlockAt(row.entry)) })
        }
        for (i in 0..values.size) {
            let id = reader.ValueIdAt(UInt32(i))
            let value = MakeValue(id)
            values[i] = Some(value)
            if (!value.IsGlobal()) {
                value.AppendAttributeInfo(DecodeArenaCodeGenAttributes(reader.ValueAttributes(id)))
                value.SetDebugLocation(reader.DecodeLocation(reader.ValueLocation(id)))
                ApplyArenaCodeGenAnnotations(value, reader, reader.ValueAnnotations(id))
                valueIds[value.nodeId] = i
            }
        }
        let root = reader.ReadGroup(reader.RootGroup())
        for (i in 0..Int64(root.paramLen)) { ParameterAt(i).SetOwnerFunc(function) }

        for (i in 0..blocks.size) {
            let blockId = UInt32(i)
            var exprId = reader.ReadBlock(blockId).firstExpr
            while (exprId != ARENA_INVALID_ID) {
                let expr = DecodeArenaCodeGenExpression(this, exprId, blocks[i])
                expressions[Int64(exprId)] = Some(expr)
                blocks[i].AppendExprOnly(expr)
                let result = reader.ReadExpr(exprId).result
                if (result != ARENA_INVALID_ID) { ValueAt(result).AsLocalVar().getOrThrow().SetExpr(expr) }
                exprId = reader.ReadLink(exprId).next
            }
        }
    }

    func BlockAt(id: BlockId): Block { blocks[Int64(id)] }
    func GroupAt(id: GroupId): BlockGroup { groups[Int64(id)] }
    func ValueAt(id: ValId): Value { values[Int64(ArenaValueIndex(id))].getOrThrow() }
    func ExpressionAt(id: ExprId): Expression { expressions[Int64(id)].getOrThrow() }
    func ValueIndex(value: Value): Option<Int64> { valueIds.get(value.nodeId) }
    func BlockIndex(block: Block): Option<Int64> { blockIds.get(block.nodeId) }
    func Root(): GroupSlot { reader.ReadGroup(reader.RootGroup()) }

    func ParameterAt(index: Int64): Parameter {
        let row = Root()
        return ValueAt(reader.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), UInt32(index)))
            .AsParameter().getOrThrow()
    }

    func ReturnValue(): Option<LocalVar> {
        let id = Root().returnValue
        if (id == ARENA_INVALID_ID) { return None }
        return ValueAt(id).AsLocalVar()
    }

    private func MakeValue(id: ValId): Value {
        let row = reader.ReadValue(id)
        let (name, sourceName) = reader.ValueNames(id)
        let tag = ArenaValueTag(id)
        return match (tag) {
            case t where t == ARENA_LOCAL =>
                let value = LocalVar(symbols.TypeAt(row.typeId), ArenaCodeGenString(reader, name), None)
                value.SetSrcCodeIdentifier(ArenaCodeGenString(reader, sourceName))
                value.SetRetValue(row.meta == 1)
                value
            case t where t == ARENA_PARAMETER =>
                let value = Parameter(symbols.TypeAt(row.typeId), ArenaCodeGenString(reader, name), None)
                value.SetSrcCodeIdentifier(ArenaCodeGenString(reader, sourceName))
                value
            case t where t == ARENA_LITERAL => MakeLiteral(row.meta)
            case t where t == ARENA_GLOBAL => symbols.GlobalReference(row.meta, name)
            case t where t == ARENA_FUNCTION => symbols.FunctionReference(row.meta, name)
            case t where t == ARENA_BLOCK => BlockAt(row.meta)
            case t where t == ARENA_GROUP => GroupAt(row.meta)
            case _ => throw IllegalArgumentException("invalid CHIR arena value tag")
        }
    }

    private func MakeLiteral(id: ConstId): LiteralValue {
        let row = reader.Types().ReadConstant(id)
        let literal: LiteralValue = match (row.kind) {
            case 0 => NullLiteral()
            case 1 => BoolLiteral(row.bits != 0)
            case 2 => IntLiteral(row.bits)
            case 3 => FloatLiteral(Float64.fromBits(row.bits))
            case 4 => RuneLiteral(Rune(UInt32(row.bits)))
            case 5 => StringLiteral(reader.Types().ReadString(UInt32(row.bits)))
            case 6 => UnitLiteral()
            case _ => throw IllegalArgumentException("invalid CHIR arena literal kind")
        }
        if (let Some(ty) <- symbols.OptionalType(row.typeId)) { literal.SetType(ty) }
        return literal
    }
}

func ArenaCodeGenString(reader: ChirBodyReader, id: StrId): String {
    if (id == ARENA_INVALID_ID) { return "" }
    return reader.Types().ReadString(id)
}

func ApplyArenaCodeGenAnnotations(node: Base, reader: ChirBodyReader, span: ArenaSpan): Unit {
    for (i in 0..Int64(span.len)) {
        let row = reader.ReadAnnotation(span, UInt32(i))
        match (row.kind) {
            case 1 => node.SetNeedCheckArrayBound(row.bits != 0)
            case 3 => node.SetDebugLocationInfoForWarning(reader.DecodeLocation(row.bits))
            case 10 =>
                if (row.present) {
                    let low = Int64(row.bits & UInt64(Int64.Max))
                    let number = if (row.bits >> 63 != 0) { Int64.Min + low } else { low }
                    node.SetEnumCaseIndex(Some(number))
                }
            case _ => ()
        }
    }
}

private let arenaHighAttributes = [
    Attribute.FAST_NATIVE, Attribute.NO_HEAP_ALLOC, Attribute.NO_WRITE_BARRIER_REC,
    Attribute.NO_STACK_GROW, Attribute.NO_WRITE_BARRIER, Attribute.SYSTEM_STACK
]

func DecodeArenaCodeGenAttributes(words: (UInt64, UInt64)): AttributeInfo {
    let (low, high) = words
    let info = AttributeInfo(low)
    if (high != 0) {
        for (attr in arenaHighAttributes) {
            if ((high & (1u64 << UInt64(AttributeIndex(attr) - 64))) != 0) { info.Enable(attr) }
        }
    }
    return info
}
