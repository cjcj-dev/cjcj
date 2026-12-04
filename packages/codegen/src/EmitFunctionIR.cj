package cjcj::codegen

import cjcj::chir.{Attribute, ARENA_INVALID_ID}
import cjcj::chir.Function
import cjcj::option.MockMode

private class FunctionGeneratorImpl {
    private let cgMod: CGModule
    private let chirFunc: Function
    private var cgFunction: Option<CGFunction> = None

    public init(cgMod: CGModule, chirFunc: Function) {
        this.cgMod = cgMod
        this.chirFunc = chirFunc
    }

    func EmitIR(arena: Option<ArenaCodeGenBody>): Unit {
        let cgFunc = cgMod.GetOrInsertCGFunction(chirFunc)
        cgFunction = cgFunc
        let rawFunction = cgFunc.GetRawFunction()
        let options = cgMod.GetCGContext().GetCompileOptions()
        let isMockMode = options.mock == MockMode.ON || options.enableCompileTest
        let shouldGenDebugInfo = isMockMode || arena.isSome()
        if (shouldGenDebugInfo) {
            if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                diBuilder.SetSubprogram(chirFunc, rawFunction, isDefinition: arena.isSome() ||
                    unsafe { LLVMIsDeclaration(rawFunction) } == 0)
            }
        }
        if (let Some(body) <- arena) {
            cgMod.MapFunctionParameters(chirFunc, cgFunc)
            if (!ShouldReturnVoid(chirFunc)) {
                SetSRetAttrForStructReturnType(chirFunc.GetFuncType().getOrThrow(), rawFunction)
            }
            if (body.Root().entry != ARENA_INVALID_ID) {
                EmitArenaBasicBlocks(cgMod, body, cgFunc)
                EmitCjStringInitializationCalls(cgMod, chirFunc)
                // O2: move throw-only raise blocks into cold helpers so small
                // checked accessors stay under the inline threshold.
                let _ = OutlineColdRaiseBlocks(cgMod, rawFunction)
            }
            if (!unsafe { LLVMGetSubprogram(rawFunction) }.isNull()) {
                cgMod.GetCGContext().debugValue = LLVMNullValue()
                if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                    diBuilder.FinalizeSubProgram(rawFunction)
                }
            }
        }
        if ((options.enableTimer || options.enableMemoryCollect)) {
            if (let Some(genericDecl) <- chirFunc.GetGenericDecl()) {
                if (genericDecl.TestAttr(Attribute.IMPORTED)) {
                    AddFnAttr(rawFunction, GENERIC_DECL_IN_IMPORTED_PKG_ATTR)
                } else {
                    AddFnAttr(rawFunction, GENERIC_DECL_IN_CURRENT_PKG_ATTR)
                }
            }
        }
        if (chirFunc.IsLambda()) {
            AddFnAttr(rawFunction, FUNC_USED_BY_CLOSURE)
        }
    }

    public func GetCGFunction(): Option<CGFunction> {
        return cgFunction
    }
}

public func EmitFunctionIR(cgMod: CGModule, chirFunc: Function, arenaOwner!: Bool = true): Option<CGFunction> {
    let generator = FunctionGeneratorImpl(cgMod, chirFunc)
    let context = cgMod.GetCGContext().GetCGPkgContext()
    if (let Some(reader) <- cgMod.GetFrozenBody(chirFunc)) {
        let symbols = context.arenaSymbols
        let id = reader.FunctionId()
        try {
            cgMod.WithArenaBody(chirFunc, reader, { body => generator.EmitIR(Some(body)) })
            if (arenaOwner) { context.RecordArenaEmission() }
        } finally {
            if (arenaOwner) { symbols.pkg.DetachBody(id) }
            else { cgMod.ReleaseBorrowedArenaBody(id) }
        }
    } else {
        generator.EmitIR(None)
    }
    return generator.GetCGFunction()
}
