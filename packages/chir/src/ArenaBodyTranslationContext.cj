package cjcj::chir

class ArenaBodyTranslationContext {
    let builder: CHIRBuilder
    let mono: Option<ArenaMonoFunctions>
    let pool: ArenaLocalInternPool
    let chirType: CHIRType
    let globals: FaithfulAST2CHIRNodeMap
    let context: CHIRContext
    let baseExceptionType: Option<Type>

    init(types: ChirTypeArena, baseTypes: CHIRType, globals: FaithfulAST2CHIRNodeMap, context: CHIRContext,
        baseExceptionType: Option<Type>, mono!: Option<ArenaMonoFunctions> = None) {
        this.mono = mono
        pool = ArenaLocalInternPool(types)
        builder = CHIRBuilder(context, functionWorker: true)
        chirType = baseTypes.Fork(builder)
        this.globals = globals
        this.context = context
        this.baseExceptionType = baseExceptionType
    }
}
