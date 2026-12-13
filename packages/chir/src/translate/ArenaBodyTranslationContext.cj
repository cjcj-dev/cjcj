package cjcj::chir.translate

import cjcj::chir.*

class ArenaBodyTranslationContext {
    let builder: CHIRBuilder
    let mono: Option<ArenaMonoFunctions>
    let pool: ArenaLocalInternPool
    let chirType: CHIRType
    let state: ArenaFunctionValues

    init(types: ChirTypeArena, baseTypes: CHIRType, context: CHIRContext, isComputingAnnos: Bool,
        mono!: Option<ArenaMonoFunctions> = None) {
        state = ArenaFunctionValues(isComputingAnnos)
        this.mono = mono
        pool = ArenaLocalInternPool(types)
        builder = CHIRBuilder(context, functionWorker: true)
        chirType = baseTypes.Fork(builder)
    }
}
