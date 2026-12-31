package cjcj::chir.opt

import cjcj::basic.OptRemarks
import cjcj::chir.*

func ArenaRemarkName(types: ChirTypeReader, id: FuncId): String {
    if (id == ARENA_INVALID_ID) { return "<unknown>" }
    let row = types.ReadFunction(id)
    if (row.sourceName != ARENA_INVALID_ID) {
        let name = types.ReadString(row.sourceName)
        if (!name.isEmpty()) { return name }
    }
    return ArenaInlineFunctionName(types, id)
}

func ArenaCallRemark(body: ChirFuncArena, expr: ExprId, target: FuncId, pass: String,
    applied: Bool, reason: String): Unit {
    if (!OptRemarks.IsEnabled()) { return }
    let types = body.Types()
    let callee = if (target == ARENA_INVALID_ID) { "<indirect>" } else { ArenaRemarkName(types, target) }
    OptRemarks.Record(pass, applied, ArenaRemarkName(types, body.FunctionId()), reason, "callee=${callee} site=${expr}")
}
