package cjcj::codegen

import cjcj::chir.*


public struct ArenaVal <: Equatable<ArenaVal> {
    let state: ArenaEmitState
    let id: ValId

    init(state: ArenaEmitState, id: ValId) {
        this.state = state
        this.id = id
    }

    public operator func ==(other: ArenaVal): Bool { id == other.id && refEq(state, other.state) }
    func Tag(): UInt8 { ArenaValueTag(id) }
    func Index(): Int64 { Int64(ArenaValueIndex(id)) }
    func IsParameter(): Bool { Tag() == ARENA_PARAMETER }
    func IsLocalVar(): Bool { Tag() == ARENA_LOCAL }
    func IsRetValue(): Bool { IsLocalVar() && state.reader.ReadValue(id).meta == 1 }
    func TypeId(): ChirTypeId { state.reader.ReadValue(id).typeId }
    func GetType(): Option<ArenaTypeRef> { state.symbols.OptionalType(TypeId()) }
    func DefExpr(): Option<ArenaExpr> {
        let expr = state.reader.ReadValue(id).defExpr
        if (expr == ARENA_INVALID_ID) { return None }
        return state.ExpressionAt(expr)
    }
    func SoleUser(): Option<ArenaExpr> {
        let row = state.reader.ReadValue(id)
        if (row.userLen != 1) { return None }
        return state.ExpressionAt(state.reader.User(id, 0))
    }
    func AsFunction(): Option<ArenaFunction> {
        if (Tag() != ARENA_FUNCTION) { return None }
        return state.symbols.FunctionReference(state.reader.ReadValue(id).meta, state.reader.ValueNames(id)[0], TypeId())
    }
    func AsGlobal(): Option<ArenaGlobal> {
        if (Tag() != ARENA_GLOBAL) { return None }
        return state.symbols.GlobalReference(state.reader.ReadValue(id).meta, state.reader.ValueNames(id)[0], TypeId())
    }
    func AsLocalVar(): Option<ArenaVal> { if (IsLocalVar()) { Some(this) } else { None } }
    func GetEnumCaseIndex(): Option<Int64> {
        let span = state.reader.ValueAnnotations(id)
        for (i in 0..span.len) {
            let row = state.reader.ReadAnnotation(span, i)
            if (row.kind == 10 && row.present) { return ArenaSignedBits(row.bits) }
        }
        return None
    }
    func ConstSlot(): ConstSlot { state.reader.Types().ReadConstant(state.reader.ReadValue(id).meta) }
    func TestAttr(attr: Attribute): Bool {
        if (let Some(fn) <- AsFunction()) { return fn.TestAttr(attr) }
        if (let Some(global) <- AsGlobal()) { return global.TestAttr(attr) }
        let (low, high) = state.reader.ValueAttributes(id)
        let bit = AttributeIndex(attr)
        return if (bit < 64) { (low & (1u64 << UInt64(bit))) != 0 }
            else { (high & (1u64 << UInt64(bit - 64))) != 0 }
    }
    func GetIdentifierWithoutPrefix(): String {
        let name = GetIdentifier()
        return if (name.isEmpty()) { name } else { name[1..] }
    }
    func GetIdentifier(): String { ArenaCodeGenString(state.reader, state.reader.ValueNames(id)[0]) }
    func GetSrcCodeIdentifier(): String { ArenaCodeGenString(state.reader, state.reader.ValueNames(id)[1]) }
}

func ArenaSignedBits(bits: UInt64): Int64 {
    let low = Int64(bits & UInt64(Int64.Max))
    return if ((bits >> 63) == 0) { low } else { Int64.Min + low }
}
