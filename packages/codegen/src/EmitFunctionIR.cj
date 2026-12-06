package cjcj::codegen

import cjcj::basic.Linkage
import cjcj::chir.{Attribute, ARENA_INVALID_ID}
import cjcj::chir.Function
import cjcj::option.{ArchType, MockMode, OutputMode}

private class FunctionGeneratorImpl {
    private let cgMod: CGModule
    private let chirFunc: Function
    private var cgFunction: Option<CGFunction> = None

    public init(cgMod: CGModule, chirFunc: Function) {
        this.cgMod = cgMod
        this.chirFunc = chirFunc
    }

    func EmitIR(arena: Option<ArenaEmitState>): Unit {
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
                SetSRetNoAlias(rawFunction)
            }
            if (body.Root().entry != ARENA_INVALID_ID) {
                if (options.target.arch == ArchType.WASM32 && options.outputMode == OutputMode.SHARED_LIB &&
                    chirFunc.IsCFunc() && chirFunc.GetLinkTypeInfo() == Linkage.EXTERNAL &&
                    !chirFunc.TestAttr(Attribute.FOREIGN) && !chirFunc.TestAttr(Attribute.PRIVATE) &&
                    !chirFunc.TestAttr(Attribute.IMPORTED) && !chirFunc.IsLambda()) {
                    let name = GetCodeGenGlobalName(chirFunc)
                    // The C entry has the source name. Wrappers for private and
                    // foreign functions carry a package-qualified name.
                    if (name == chirFunc.GetSrcCodeIdentifier() && !name.contains(":")) {
                        AddFnStringAttr(rawFunction, "wasm-export-name", attrValue: name)
                    }
                }
                EmitArenaBasicBlocks(cgMod, body, cgFunc)
                EmitCjStringInitializationCalls(cgMod, chirFunc)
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
