package cjcj::chir.translate

import cjcj::chir.*

class ArenaBodyTranslationContext {
    let mono: Option<ArenaMonoFunctions>
    let pool: ArenaLocalInternPool
    let chirType: ArenaCHIRType
    let state: ArenaFunctionValues

    init(types: ChirTypeArena, baseTypes: ArenaCHIRType, isComputingAnnos: Bool,
        mono!: Option<ArenaMonoFunctions> = None) {
        state = ArenaFunctionValues(isComputingAnnos)
        this.mono = mono
        pool = ArenaLocalInternPool(types)
        chirType = baseTypes.Fork(pool)
    }
}
