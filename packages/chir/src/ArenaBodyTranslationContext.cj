package cjcj::chir

class ArenaBodyTranslationContext {
    let pool: ArenaLocalInternPool
    let chirType: CHIRType
    let globals: FaithfulAST2CHIRNodeMap
    let context: CHIRContext
    let baseExceptionType: Option<Type>

    init(types: ChirTypeArena, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap, context: CHIRContext,
        baseExceptionType: Option<Type>) {
        pool = ArenaLocalInternPool(types)
        this.chirType = chirType
        this.globals = globals
        this.context = context
        this.baseExceptionType = baseExceptionType
    }
}
