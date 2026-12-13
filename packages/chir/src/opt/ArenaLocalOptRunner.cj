package cjcj::chir.opt

import cjcj::chir.*

public class ArenaLocalOptRunner {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64, loads!: Bool = true,
        getOrThrow!: Bool = true, allocates!: Bool = true, debugLoads!: Bool = false): Int64 {
        return pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                let fn = pkg.typeArena.ReadFunction(body.FunctionId())
                var count = 0
                if (!ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    if (loads) { count += ArenaRedundantLoadElimination.Run(body, isDebug: debugLoads) }
                    if (getOrThrow) { count += ArenaRedundantGetOrThrowElimination.Run(body) }
                }
                if (allocates) { count += ArenaUselessAllocateElimination.Run(body) }
                count
            })
        })
    }
}
