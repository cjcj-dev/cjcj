package cjcj::chir

// A packed list of type IDs cannot be passed as a value or string span.
// Views borrow the current payload. Reacquire after SetExprPayload.
struct ArenaTypeArgs {
    let span: ArenaSpan

    init(word: UInt64) { span = ArenaSpan.Unpack(word) }

    prop len: UInt32 { get() { span.len } }

    func At(body: ChirBodyReader, index: UInt32): ChirTypeId { body.IdAt(span, index) }
}

func ArenaPayloadType(body: ChirBodyReader, expr: ExprId): ChirTypeId {
    UInt32(body.WordAt(body.Payload(expr), 0))
}

func ArenaPayloadIntrinsic(body: ChirBodyReader, expr: ExprId): IntrinsicKind {
    ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(expr), 1)))
}

func ArenaSpawnClosure(body: ChirBodyReader, payload: ArenaSpan): FuncId {
    UInt32(body.WordAt(payload, 0))
}

func ArenaSpawnIdentifier(body: ChirBodyReader, payload: ArenaSpan): StrId {
    UInt32(body.WordAt(payload, 1))
}

// Also used when tracking physical fixups in the mutable arena.
const ARENA_CALL_RECEIVER: UInt32 = 1u32

// Apply and dispatch share the first two fields. The third is a super-call
// bit on apply and an overflow strategy on dispatch.
struct ArenaCallPayload {
    private let body: ChirBodyReader
    private let words: ArenaSpan

    init(body: ChirBodyReader, words: ArenaSpan) {
        this.body = body
        this.words = words
    }

    prop typeArgs: ArenaTypeArgs { get() { ArenaTypeArgs(body.WordAt(words, 0)) } }
    prop receiver: ChirTypeId { get() { UInt32(body.WordAt(words, ARENA_CALL_RECEIVER)) } }
    prop isSuperCall: Bool { get() { body.WordAt(words, 2) != 0 } }
    prop overflow: UInt64 { get() { body.WordAt(words, 2) } }

    prop virtualOffset: Option<UInt64> {
        get() {
            if (body.WordAt(words, 3) == 0) { return None }
            return Some(body.WordAt(words, 4))
        }
    }
}

struct ArenaLambdaPayload {
    private let body: ChirBodyReader
    private let words: ArenaSpan

    init(body: ChirBodyReader, words: ArenaSpan) {
        this.body = body
        this.words = words
    }

    prop signature: ChirTypeId { get() { UInt32(body.WordAt(words, 0)) } }
    prop identifier: StrId { get() { UInt32(body.WordAt(words, 1)) } }
    prop sourceName: StrId { get() { UInt32(body.WordAt(words, 2)) } }
    prop flags: UInt64 { get() { body.WordAt(words, 3) } }
    prop generics: ArenaTypeArgs { get() { ArenaTypeArgs(body.WordAt(words, 4)) } }
    prop defaultHost: ValId { get() { UInt32(body.WordAt(words, 5)) } }
    prop genericDecl: ExprId { get() { UInt32(body.WordAt(words, 6)) } }
}
