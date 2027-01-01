package cjcj::chir.opt

import cjcj::chir.*

public class ArenaLocalOptRunner {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64, loads!: Bool = true,
        getOrThrow!: Bool = true, allocates!: Bool = true, debugLoads!: Bool = false,
        typeFacts!: Bool = false, hierarchy!: Bool = true, hoistTypeInfo!: Bool = false,
        selected!: (FuncId) -> Bool = { _ => true }): Int64 {
        let truth = if (typeFacts) { Some(ArenaTruthConstants(pkg.typeArena)) } else { None<ArenaTruthConstants> }
        return pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                if (!selected(body.FunctionId())) { return 0 }
                let fn = pkg.typeArena.ReadFunction(body.FunctionId())
                var count = 0
                if (!ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    if (loads) { count += ArenaRedundantLoadElimination.Run(body, isDebug: debugLoads) }
                    if (getOrThrow) { count += ArenaRedundantGetOrThrowElimination.Run(body) }
                    // After load elimination, which turns reloads of a slot into one object.
                    if (let Some(constants) <- truth) {
                        count += ArenaTypeNarrowing.Run(body, constants, hierarchy: hierarchy)
                    }
                    if (hoistTypeInfo) {
                        count += ArenaTypeInfoHoist.Run(body)
                        count += ArenaJumpThreading.Run(body)
                    }
                }
                if (allocates) { count += ArenaUselessAllocateElimination.Run(body) }
                count
            })
        })
    }
}
