// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, Range as BasicRange, SourceManager}
import cjcj::modules.SemaImportManager
import cjcj::sema.NativeFFI.ArkTS.Utils.*

// The checker supplies its type resolver and symbol collector. Keeping these callbacks here
// lets the checker import the pass without a package dependency in the opposite direction.
public class ArkTSLoweringContext {
    public let ctx: ASTContext
    public let diag: DiagnosticEngine
    public let sources: SourceManager
    public let imports: SemaImportManager
    public let classify: (Option<Type>, Bool) -> ArkTSTypeDesc
    public let collect: (Node) -> Unit
    public let arktsSupportRefs: HashMap<Node, Decl>
    public init(ctx: ASTContext, diag: DiagnosticEngine, sources: SourceManager, imports: SemaImportManager,
        classify: (Option<Type>, Bool) -> ArkTSTypeDesc, collect: (Node) -> Unit, supportRefs: HashMap<Node, Decl>) {
        this.ctx = ctx
        this.diag = diag
        this.sources = sources
        this.imports = imports
        this.classify = classify
        this.collect = collect
        this.arktsSupportRefs = supportRefs
    }
}

private func SupportPackage(name: String): String {
    match (name) {
        case "BigInt" | "__cj_arkts_BigInt" => "std.math.numeric"
        case "Exception" | "Option" => ARKTS_CORE_PACKAGE
        case n where n == ARKTS_CONVERSION_ALIAS || n == ARKTS_CONVERSION_EXCEPTION => ARKTS_CORE_PACKAGE
        case n where n == ARKTS_RUNTIME_EXCEPTION || n == ARKTS_BUSINESS_EXCEPTION => ARKTS_LANGUAGE_PACKAGE
        case n where n == ARKTS_INTEROP_PACKAGE => ARKTS_INTEROP_FULL_PACKAGE
        case n where n == ARKTS_CONTEXT_ABI_PACKAGE => ARKTS_CONTEXT_ABI_FULL_PACKAGE
        case _ => ""
    }
}

private func FindSupport(imports: SemaImportManager, pkg: String, name: String): Option<Decl> {
    let candidates = imports.GetCjoManager().GetPackageMembers(pkg).get(name) ?? ArrayList<Decl>()
    let fallback = if (pkg == ARKTS_CORE_PACKAGE) { imports.GetCoreDecl<Decl>(name) }
        else { imports.GetImportedDecl<Decl>(pkg, name) }
    let all = ArrayList<Decl>(candidates)
    if (let Some(d) <- fallback) { all.add(d) }
    for (d in all) {
        if (d.identifier.Val() == name && Ty.IsTyCorrect(d.GetTy()) && (d.fullPackageName == pkg ||
            (name == ARKTS_BUSINESS_EXCEPTION && d.fullPackageName == ARKTS_BUSINESS_EXCEPTION_PACKAGE) ||
            (name == ARKTS_RUNTIME_EXCEPTION && d.fullPackageName == ARKTS_CONTEXT_ABI_PACKAGE))) { return d }
    }
    return None
}

public func BindArkTSSupportReferences(owner: Decl, root: Node, imports: SemaImportManager, diag: DiagnosticEngine,
    references: HashMap<Node, Decl>, diagnosticName: String, anchor!: Option<Decl> = None,
    reported!: HashSet<Decl> = HashSet<Decl>(), entryReports!: Option<HashSet<BasicRange>> = None): Bool {
    let staged = HashMap<Node, Decl>()
    let resolved = HashMap<String, Option<Decl>>()
    let valid = [true]
    Walker(root, visitPre: { node =>
        var ref: Option<Reference> = None
        var generic = false
        if (let Some(e) <- (node as RefExpr)) { ref = e.ref; generic = !e.typeArguments.isEmpty() }
        if (let Some(t) <- (node as RefType)) { ref = t.ref; generic = !t.typeArguments.isEmpty() }
        if (let Some(r) <- ref) {
            let name = r.identifier.Val()
            let pkg = SupportPackage(name)
            if (let Some(d) <- r.target) {
                if (!pkg.isEmpty() || name == ARKTS_CONTEXT_CURRENT) { staged[node] = d }
            } else if (!pkg.isEmpty()) {
                let packageRef = name == ARKTS_INTEROP_PACKAGE || name == ARKTS_CONTEXT_ABI_PACKAGE
                let declName = if (name == ARKTS_CONVERSION_ALIAS) { ARKTS_CONVERSION_EXCEPTION }
                    else if (name == "__cj_arkts_BigInt") { "BigInt" } else { name }
                var target: Option<Decl> = None
                if (resolved.contains(name)) { target = resolved[name] }
                else if (packageRef) {
                    if (let Some(file) <- owner.curFile) {
                        for (spec in file.imports) {
                            if (spec.content.GetImportedPackageName() == pkg) {
                                if (let Some(pd) <- imports.GetPackageDecl(pkg)) { target = pd }
                                break
                            }
                        }
                    }
                } else { target = FindSupport(imports, pkg, declName) }
                resolved[name] = target
                if (let Some(d) <- target) {
                    r.target = d
                    r.targets.clear()
                    r.targets.add(d)
                    if (!generic && !packageRef && let Some(ty) <- d.GetTy()) { node.SetTy(ty) }
                    staged[node] = d
                } else {
                    let at = anchor ?? owner
                    let runtimeMissing = IsArkTSConversionExceptionSupport(declName)
                    // A member's missing import must leave the class runtime diagnostic available.
                    if ((valid[0] || (runtimeMissing && anchor.isSome() && entryReports.isNone())) &&
                        (entryReports?.add(BasicRange(owner.begin, owner.end)) ?? true)) {
                        if (runtimeMissing && reported.add(at)) {
                            let kind = if (at is ClassDecl) { "class" } else if (at is InterfaceDecl) { "interface" } else { "function" }
                            let name = if (anchor.isSome()) { at.identifier.Val() } else { diagnosticName }
                            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_runtime_unavailable, at, kind, name).Emit()
                        } else if (!runtimeMissing) {
                            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_support_unavailable, owner, diagnosticName).Emit()
                        }
                    }
                    valid[0] = false
                }
            }
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
    if (valid[0]) { for ((node, decl) in staged) { references[node] = decl } }
    return valid[0]
}

func Params(fb: FuncBody): ArrayList<FuncParam> {
    let params = ArrayList<FuncParam>()
    for (list in fb.paramLists) { params.add(all: list.params) }
    return params
}

func CollectBody(lower: ArkTSLoweringContext, fb: FuncBody, params: ArrayList<FuncParam>, block: Block): Unit {
    let ctx = lower.ctx
    let scope = ctx.currentScopeName
    let level = ctx.currentScopeLevel
    try {
        ctx.currentScopeName = if (params.isEmpty()) { fb.scopeName } else { params[0].scopeName }
        if (params.isEmpty() && let Some(i) <- ctx.currentScopeName.lastIndexOf("_")) {
            let name = ctx.currentScopeName
            ctx.currentScopeName = name[..i] + "0" + name[i+1..]
        }
        ctx.currentScopeLevel = fb.scopeLevel + 1
        let start = ctx.symbolTable.size
        for (statement in block.body) { lower.collect(statement) }
        for (i in start..ctx.symbolTable.size) {
            let sym = ctx.symbolTable[i]
            if (let Some(n) <- sym.node && let Some(d) <- (n as Decl)) {
                ctx.AddDeclName(Names(sym.name, GetScopeNameWithoutTail(sym.scopeName)), d)
            }
        }
    } finally { ctx.currentScopeName = scope; ctx.currentScopeLevel = level }
}

public func InstallArkTSBody(lower: ArkTSLoweringContext, fd: FuncDecl, code: String,
    literals: HashMap<String, String>, classes: HashMap<String, Decl>, owner!: Option<Decl> = None,
    reported!: HashSet<Decl> = HashSet<Decl>(), variableGetter!: Bool = false): Bool {
    let fb = fd.funcBody ?? return false
    let body = ASTFactory(lower.diag, lower.sources).CreateForeignBody(fd, code) ?? return false
    let params = Params(fb)
    let args = HashMap<String, FuncParam>()
    for (i in 0..params.size) { args[ARKTS_PLACEHOLDER_ARGUMENT + i.toString()] = params[i] }
    let staged = HashMap<Node, Decl>()
    Walker(body, visitPre: { node =>
        node.curFile = fd.curFile
        node.begin = fd.begin
        node.end = fd.end
        if (let Some(lit) <- (node as LitConstExpr) && let Some(v) <- ArkTSRebindPlaceholderLiteral(lit.rawString, literals)) {
            lit.stringValue = v
        }
        if (let Some(rt) <- (node as RefType)) { BindArkTSRefTypePlaceholder(rt, classes, staged) }
        if (let Some(e) <- (node as RefExpr)) {
            let name = e.ref.identifier.Val()
            if (variableGetter && name == ARKTS_CONVERSION_EXCEPTION) { e.ref.identifier = SrcIdentifier(ARKTS_CONVERSION_ALIAS) }
            if (let Some(param) <- args.get(name)) {
                e.ref.identifier = param.identifier
                e.ref.target = param
                if (let Some(t) <- (param.typeNode?.GetTy() ?? None)) { e.SetTy(t) }
                e.begin = fd.end
            } else if (name == ARKTS_SELF && let Some(d) <- owner) {
                e.isThis = true
                e.ref.identifier = SrcIdentifier("this")
                e.ref.target = d
                if (let Some(t) <- d.GetTy()) { e.SetTy(t) }
            } else if (let Some(d) <- classes.get(name)) {
                e.ref.identifier = d.identifier
                e.ref.target = d
                e.ref.targets.clear()
                e.ref.targets.add(d)
                if (let Some(t) <- d.GetTy()) { e.SetTy(t) }
            }
        }
        if (let Some(ret) <- (node as ReturnExpr)) { ret.refFuncBody = fb }
        VisitAction.WALK_CHILDREN
    }).Walk()
    let diagnosticName = if (fd.TestAttr(Attribute.CONSTRUCTOR) && owner.isSome()) { owner.getOrThrow().identifier.Val() }
        else if (let Some(p) <- fd.propDecl) { p.identifier.Val() }
        else { literals.get(ARKTS_PLACEHOLDER_MEMBER) ?? fd.identifier.Val() }
    if (!BindArkTSSupportReferences(fd, body, lower.imports, lower.diag, staged, diagnosticName,
        anchor: owner, reported: reported)) {
        fd.EnableAttr(Attribute.IS_BROKEN)
        fb.EnableAttr(Attribute.IS_BROKEN)
        return false
    }
    fb.body = body
    for ((node, decl) in staged) { lower.arktsSupportRefs[node] = decl }
    CollectBody(lower, fb, params, body)
    return true
}

public class ArkTSLocator {
    public let receiver: ArkTSReceiverKind
    public let literals = HashMap<String, String>()
    public let depth: Int64
    public init(decl: Decl, moduleName: String, options: HashMap<String, String>) {
        receiver = ArkTSReceiverFor(options.contains("module"), moduleName)
        literals[ARKTS_PLACEHOLDER_MODULE] = moduleName
        literals[ARKTS_PLACEHOLDER_NAME] = options.get("foreignName") ?? decl.identifier.Val()
        literals[ARKTS_PLACEHOLDER_CLASS] = literals[ARKTS_PLACEHOLDER_NAME]
        let segments = ArkTSNamespaceSegments(options.get("namespace") ?? "")
        depth = segments.size
        for (i in 0..depth) { literals[ARKTS_PLACEHOLDER_NAMESPACE + i.toString() + "__"] = segments[i] }
    }
}

private func FoldOptions(decl: Decl, diag: DiagnosticEngine): Option<HashMap<String, String>> {
    let opts = HashMap<String, String>()
    let status = ArkTSDeclOptions(decl, opts)
    let functionWrapper = decl is FuncDecl && !IsGlobalVar(decl)
    if (status.problem != ArkTSOptionProblem.NONE) {
        if (functionWrapper) {
            let at = status.at ?? decl
            match (status.problem) {
                case ArkTSOptionProblem.DUPLICATE =>
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_option_duplicated, at,
                        status.option, decl.identifier.Val()).Emit()
                case ArkTSOptionProblem.ILL_FORMED_VALUE =>
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_global_var_value_invalid, at).Emit()
                case ArkTSOptionProblem.ILL_FORMED_NAMESPACE =>
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_namespace_invalid, at,
                        opts.get("namespace") ?? "", decl.identifier.Val()).Emit()
                case _ =>
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_option_invalid, decl, decl.identifier.Val()).Emit()
            }
        } else { DiagnoseArkTSOptionProblem(diag, decl, opts, status) }
        decl.EnableAttr(Attribute.IS_BROKEN)
        return None
    }
    return opts
}

public func GetArkTSLocator(decl: Decl, pkg: Package, diag: DiagnosticEngine): Option<ArkTSLocator> {
    let opts = FoldOptions(decl, diag) ?? return None
    return ResolveLocator(decl, pkg, diag, opts)
}

private func ResolveLocator(decl: Decl, pkg: Package, diag: DiagnosticEngine,
    opts: HashMap<String, String>): Option<ArkTSLocator> {
    let functionWrapper = decl is FuncDecl && !IsGlobalVar(decl)
    if (let Some(owner) <- (decl as ClassLikeDecl)) {
        if (let Some(moduleName) <- ResolveArkTSModule(owner, opts, pkg, diag)) { return ArkTSLocator(decl, moduleName, opts) }
    } else {
        var moduleAt: Node = decl
        for (a in decl.annotations) {
            if (a.kind != Anno.ARKTS) { continue }
            if (!functionWrapper) {
                for ((key, value) in opts) {
                    if (ArkTSOptionValueEmpty(value)) {
                        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_empty, a, key).Emit()
                        decl.EnableAttr(Attribute.IS_BROKEN)
                        return None
                    }
                }
                break
            }
            for (arg in a.args) {
                if (let Some(e) <- arg.expr && let Some(lit) <- (e as LitConstExpr)) {
                    let key = arg.name.Val()
                    if (key == "module") { moduleAt = lit }
                    if (lit.kind != LitConstKind.STRING || !ArkTSOptionValueEmpty(lit.stringValue)) { continue }
                    let kind = match (key) {
                        case "foreignName" => DiagKindRefactor.sema_arkts_foreign_name_empty
                        case "namespace" => DiagKindRefactor.sema_arkts_foreign_namespace_empty
                        case _ => DiagKindRefactor.sema_arkts_foreign_module_empty
                    }
                    DiagnoseRefactor(diag, kind, lit, decl.identifier.Val()).Emit()
                    decl.EnableAttr(Attribute.IS_BROKEN)
                    return None
                }
            }
        }
        let moduleName = opts.get("module") ?? pkg.fullPackageName
        if (moduleName.isEmpty()) {
            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_unsupported_signature, decl, decl.identifier.Val()).Emit()
        } else if (opts.contains("module") && ArkTSModulePathLike(moduleName)) {
            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_module_path_invalid, moduleAt, moduleName, decl.identifier.Val()).Emit()
        } else { return ArkTSLocator(decl, moduleName, opts) }
    }
    decl.EnableAttr(Attribute.IS_BROKEN)
    return None
}

class Signature {
    let params: ArrayList<FuncParam>
    let types = ArrayList<ArkTSTypeDesc>()
    let result: ArkTSTypeDesc
    var rest = ARKTS_NO_REST
    var optionalStart: Int64 = 0
    var valid = true
    init(lower: ArkTSLoweringContext, fd: FuncDecl, fb: FuncBody, topLevel!: Bool = false) {
        params = Params(fb)
        result = lower.classify(fb.retType, false)
        if (topLevel && !ArkTSTypeDescGeneratable(result)) {
            DiagnoseReturn(lower, fd, fb, true)
            valid = false
            return
        }
        let hasRest = ArkTSBodyHasRestParam(fb)
        let scanned = if (topLevel && !fb.paramLists.isEmpty()) {
            fb.paramLists[0].params.size
        } else { params.size }
        rest = ArkTSRestPosition(params, scanned)
        for (p in params) {
            if (topLevel) {
                if (p.isNamedParam && p.assignment.isNone()) {
                    if (!hasRest && !ArkTSParamIsBroken(p)) {
                        DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_named_param_without_default, p,
                            p.identifier.Val(), fd.identifier.Val()).Emit()
                    }
                    valid = false
                }
                if (DiagnoseArkTSDefaultedNamedParamNotOption(lower.diag, p, fd)) { valid = false }
            }
            let desc = lower.classify(p.typeNode, false)
            types.add(desc)
            if (!ArkTSTypeDescGeneratable(desc) || ArkTSTypeDescContainsNothing(desc)) {
                valid = false
                let at: Node = p.typeNode ?? p
                let name = ArkTSDeferredExternalTypeName(p.typeNode?.GetTy() ?? None)
                if (!name.isEmpty()) {
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_external_type_deferred, at, name).Emit()
                } else {
                    let imported = if (topLevel) { ArkTSTypeDescImportedEnumName(desc) } else { "" }
                    let typeName = if (!imported.isEmpty()) { imported } else if (p.typeNode.isSome()) {
                        Ty.ToString(p.typeNode?.GetTy() ?? None)
                    } else { "" }
                    let msg = DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_param_type_unsupported,
                        at, p.identifier.Val(), fd.identifier.Val(), typeName)
                    if (!imported.isEmpty()) { msg.AddNote("recompile the enum's package with the current compiler") }
                    msg.Emit()
                }
            }
        }
        if (!topLevel && !fd.TestAttr(Attribute.CONSTRUCTOR) && !ArkTSTypeDescGeneratable(result)) {
            valid = false
            DiagnoseReturn(lower, fd, fb, false)
        }
        optionalStart = params.size
        while (optionalStart > 0 && params[optionalStart-1].isNamedParam && params[optionalStart-1].assignment.isSome() &&
            types[optionalStart-1].kind == ArkTSTypeKind.OPTIONAL) { optionalStart-- }
    }

    private func DiagnoseReturn(lower: ArkTSLoweringContext, fd: FuncDecl, fb: FuncBody, topLevel: Bool): Unit {
        let written = fb.retType
        let at: Node = if (let Some(t) <- written && (!topLevel || !t.begin.IsZero())) { t } else { fd }
        let name = ArkTSDeferredExternalTypeName(written?.GetTy() ?? None)
        if (topLevel && !name.isEmpty()) {
            DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_external_type_deferred, at, name).Emit()
            return
        }
        let imported = if (topLevel) { ArkTSTypeDescImportedEnumName(result) } else { "" }
        let typeName = if (!imported.isEmpty()) { imported } else if (at is Type) {
            Ty.ToString(written?.GetTy() ?? None)
        } else { "" }
        let msg = DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported,
            at, typeName, fd.identifier.Val())
        if (!imported.isEmpty()) { msg.AddNote("recompile the enum's package with the current compiler") }
        msg.Emit()
    }
}

public func LowerArkTSFunctions(lower: ArkTSLoweringContext): Unit {
    let pkg = lower.ctx.curPackage ?? return;
    if (!PassEnabled(pkg)) { return }
    for (file in pkg.files) {
        let entryReports = HashSet<BasicRange>()
        for (decl in file.decls) {
            if (decl.TestAttr(Attribute.COMPILER_ADD) && decl.identifier.Val().startsWith(ARKTS_GENERATED_PREFIX)) {
                var anchor = decl
                for (src in file.decls) {
                    if (!src.TestAttr(Attribute.COMPILER_ADD) && src.begin == decl.begin && src.end == decl.end) {
                        anchor = src
                        break
                    }
                }
                if (!BindArkTSSupportReferences(decl, decl, lower.imports, lower.diag, lower.arktsSupportRefs,
                    anchor.identifier.Val(), anchor: anchor, entryReports: entryReports)) { decl.EnableAttr(Attribute.IS_BROKEN) }
            }
            if (let Some(fd) <- (decl as FuncDecl) && fd.TestAttr(Attribute.ARKTS_FUNCTION_WRAPPER) &&
                let Some(fb) <- fd.funcBody && fb.body.isNone() && !IsGlobalVar(fd)) {
                let options = FoldOptions(fd, lower.diag) ?? continue
                let sig = Signature(lower, fd, fb, topLevel: true)
                if (!sig.valid) { fd.EnableAttr(Attribute.IS_BROKEN); continue }
                let locator = ResolveLocator(fd, pkg, lower.diag, options) ?? continue
                if (sig.rest >= 0 && sig.types[sig.rest].kind != ArkTSTypeKind.ARRAY_COPY) {
                    let param = sig.params[sig.rest]
                    let at: Node = param.typeNode ?? param
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_rest_type_unsupported, at,
                        param.identifier.Val(), fd.identifier.Val(), Ty.ToString(param.typeNode?.GetTy() ?? None)).Emit()
                    fd.EnableAttr(Attribute.IS_BROKEN)
                    continue
                }
                let classes = HashMap<String, Decl>()
                let code = ArkTSForeignWrapperSource(sig.types, sig.result, locator.depth, ArkTSForeignLocalPrefix(sig.params),
                    sig.rest, locator.receiver, sig.optionalStart, classes)
                if (code.isEmpty()) {
                    DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_unsupported_signature, fd, fd.identifier.Val()).Emit()
                    fd.EnableAttr(Attribute.IS_BROKEN)
                } else { InstallArkTSBody(lower, fd, code, locator.literals, classes) }
            }
        }
    }
}
