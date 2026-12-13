package cjcj::sema.NativeFFI

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import cjcj::option.GlobalOptions
import cjcj::sema.{Collector, TypeCheckerImpl}
import cjcj::sema.NativeFFI.ArkTS.{SetExperimentalEnabled, SetTargetSupported, ArkTSTargetSupported, ResetState,
    DiagnoseCapabilityGate, ExperimentalEnabled, CapabilityEnabled, PassEnabled, PrepareVariablesAndEnums,
    PrepareTypeCheck, LowerArkTSClasses, LowerArkTSForeignFunctions, LowerArkTSVariables, ValidateArkTSHasThisTypes,
    CheckArkTSExportedVariables, ArkTSLoweringContext, CreateArkTSLoweringContext}

public func BeginInteropTypeCheck(options: GlobalOptions): Unit {
    SetExperimentalEnabled(options.experimentalMode)
    SetTargetSupported(ArkTSTargetSupported(options))
    ResetState()
}

public func PrepareInteropDeclarations(pkg: Package, diag: DiagnosticEngine): Unit {
    if (!CapabilityEnabled()) {
        DiagnoseCapabilityGate(pkg, diag, !ExperimentalEnabled())
    }
    PrepareVariablesAndEnums(pkg, diag)
}

public func PrepareInteropTypes(impl: TypeCheckerImpl, pkg: Package): Unit {
    if (!PassEnabled(pkg)) { return }
    let diag = impl.diag.getOrThrow()
    PrepareTypeCheck(pkg, diag, diag.GetSourceManager(), imports: impl.importManager)
}

private func ArkTSLowering(impl: TypeCheckerImpl, ctx: ASTContext): ArkTSLoweringContext {
    let diagnostics = impl.diag.getOrThrow()
    let collector = Collector(scopeManager: impl.scopeManager,
        enableMacroInLsp: impl.ci?.globalOptions.enableMacroInLSP ?? false)
    return CreateArkTSLoweringContext(ctx, diagnostics, diagnostics.GetSourceManager(), impl.importManager.getOrThrow(),
        { written => impl.SetTypeTy(ctx, written) },
        { node => collector.BuildSymbolTable(ctx, node, impl.diag, buildTrie: impl.ci?.buildTrie ?? false) })
}

// Resolve aliases across all contexts before lowering any package. Tell pre-check
// whether this pass already performed its alias resolution.
public func LowerInteropDeclarations(impl: TypeCheckerImpl, contexts: ArrayList<ASTContext>,
    desugarDefaults: (FuncDecl) -> Unit): Bool {
    if (!CapabilityEnabled()) { return false }
    for (ctx in contexts) { impl.ResolveTypeAlias(ctx) }
    for (ctx in contexts) {
        if (let Some(pkg) <- ctx.curPackage && PassEnabled(pkg)) {
            let lower = ArkTSLowering(impl, ctx)
            LowerArkTSClasses(lower, desugarDefaults,
                { ty => FFICreateOptionNoneRef(lower.imports, impl.typeManager, ty) },
                { params, result => impl.typeManager.GetFunctionTy(params, result) })
            LowerArkTSForeignFunctions(lower)
            LowerArkTSVariables(lower)
        }
    }
    return true
}

public func CheckInteropExports(impl: TypeCheckerImpl, ctx: ASTContext, pkg: Package): Unit {
    if (!PassEnabled(pkg)) { return }
    ValidateArkTSHasThisTypes(pkg, impl.diag.getOrThrow(), impl.importManager)
    CheckArkTSExportedVariables(ArkTSLowering(impl, ctx))
}
