package cjcj::codegen

import cjcj::chir.Attribute
import cjcj::chir.Function
import cjcj::option.MockMode

private class FunctionGeneratorImpl <: IRGeneratorImpl {
    private let cgMod: CGModule
    private let chirFunc: Function
    private var cgFunction: Option<CGFunction> = None

    public init(cgMod: CGModule, chirFunc: Function) {
        this.cgMod = cgMod
        this.chirFunc = chirFunc
    }

    public func EmitIR(): Unit {
        EmitIR(None)
    }

    func EmitIR(arena: Option<ArenaCodeGenBody>): Unit {
        let cgFunc = cgMod.GetOrInsertCGFunction(chirFunc)
        cgFunction = cgFunc
        let rawFunction = cgFunc.GetRawFunction()
        let options = cgMod.GetCGContext().GetCompileOptions()
        let isMockMode = options.mock == MockMode.ON || options.enableCompileTest
        let codeGenBody = cgMod.GetCodeGenBody(chirFunc)
        let shouldGenDebugInfo = isMockMode || codeGenBody.isSome()
        if (shouldGenDebugInfo) {
            if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                diBuilder.SetSubprogram(chirFunc, rawFunction)
            }
        }
        if (let Some(body) <- codeGenBody) {
            cgMod.MapFunctionParameters(chirFunc, cgFunc)
            if (!ShouldReturnVoid(chirFunc)) {
                SetSRetAttrForStructReturnType(chirFunc.GetFuncType().getOrThrow(), rawFunction)
            }
            if (let Some(entryBlock) <- body.GetEntryBlock()) {
                if (let Some(frozen) <- arena) {
                    EmitArenaBasicBlocks(cgMod, frozen, rawFunction)
                } else {
                    EmitBasicBlockIR(cgMod, entryBlock)
                }
                EmitCjStringInitializationCalls(cgMod, chirFunc)
            }
            if (!unsafe { LLVMGetSubprogram(rawFunction) }.isNull()) {
                cgMod.GetCGContext().debugValue = LLVMNullValue()
                if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
                    diBuilder.FinalizeSubProgram(rawFunction)
                }
            }
        } else {
            // Declarations are materialized by GetOrInsertCGFunction and have no body to emit.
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

public func EmitFunctionIR(cgMod: CGModule, chirFunc: Function, freeBody!: Bool = true,
    arenaOwner!: Bool = true): Option<CGFunction> {
    let generator = FunctionGeneratorImpl(cgMod, chirFunc)
    let context = cgMod.GetCGContext().GetCGPkgContext()
    if (let Some(reader) <- cgMod.GetFrozenBody(chirFunc)) {
        let symbols = context.arenaSymbols.getOrThrow()
        let id = reader.FunctionId()
        try {
            cgMod.WithArenaBody(chirFunc, reader, { body => generator.EmitIR(Some(body)) })
            if (arenaOwner) { context.RecordArenaEmission() }
        } finally {
            if (arenaOwner) { symbols.pkg.DetachBody(id) }
            else { cgMod.ReleaseBorrowedArenaBody(id) }
        }
    } else {
        IRGenerator(generator).EmitIR()
        if (freeBody && context.arenaSymbols.isNone() && let Some(body) <- chirFunc.GetBody()) {
            cgMod.GetCGContext().GetCHIRBuilder().context.FreeMemoryInFunc(body)
        }
    }
    return generator.GetCGFunction()
}
