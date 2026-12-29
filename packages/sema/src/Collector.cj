package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
private func WalkMacroCall(macrocall: Node, decl: Decl): Unit {
    let walker = Walker(decl, visitPre: { curNode: Node =>
        curNode.isInMacroCall = true
        curNode.curMacroCall = macrocall
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

public class Collector {
    public let decls: ArrayList<Decl> = ArrayList<Decl>()
    private let scopeManager: ScopeManager
    private var enableMacroInLsp: Bool = false

    public init(scopeManager!: ScopeManager = ScopeManager(), enableMacroInLsp!: Bool = false) {
        this.scopeManager = scopeManager
        this.enableMacroInLsp = enableMacroInLsp
    }

    public func BuildSymbolTable(ctx: ASTContext, pkg: Package, diag: Option<BasicDiagnosticEngine>,
        buildTrie!: Bool = true): Unit {
        ctx.curPackage = pkg
        ctx.fullPackageName = pkg.fullPackageName
        if (buildTrie) { UpdatePosLimit(pkg) }
        scopeManager.Reset()
        ctx.currentScopeLevel = 0u32
        ctx.currentMaxDepth = 0u32
        ctx.currentScopeName = TOPLEVEL_SCOPE_NAME
        let root: Node = pkg
        BuildSymbolTable(ctx, root, diag, buildTrie: buildTrie)
    }

    public func BuildSymbolTable(ctx: ASTContext, node: Node, diag: Option<BasicDiagnosticEngine>,
        buildTrie!: Bool = true): Unit {
        if (let Some(pkg) <- (node as Package)) {
            AssignPackageScopes(ctx, pkg)
        } else {
            AssignNode(ctx, node)
        }
        let collector = this
        let walkerBox = Box<Option<Walker>>(None)
        // Only the language server needs to revisit original macro calls.
        var visitPost: Option<(Node) -> VisitAction> = None
        if (enableMacroInLsp) {
            visitPost = Some({ node: Node =>
                if (let Some(file) <- (node as File)) {
                    if (let Some(currentWalker) <- walkerBox.value) {
                        for (macroCall in file.originalMacroCallNodes) {
                            let action = currentWalker.WalkNode(macroCall)
                            if (action.isStopNow()) {
                                return action
                            }
                            AddCurFile(macroCall, file: file)
                        }
                    }
                }
                VisitAction.KEEP_DECISION
            })
        }
        let walker = Walker(node, visitPre: { node: Node =>
            if (node.IsExpr()) {
                if (let Some(file) <- node.curFile) {
                    if (file.TestAttr(Attribute.FROM_COMMON_PART)) {
                        return VisitAction.SKIP_CHILDREN
                    }
                }
            }
            if (let Some(expr) <- (node as Expr)) {
                if (expr.astKind != ASTKind.FOR_IN_EXPR && expr.astKind != ASTKind.SYNCHRONIZED_EXPR) {
                    if (let Some(desugarExpr) <- expr.desugarExpr) {
                        if (let Some(currentWalker) <- walkerBox.value) {
                            let action = currentWalker.WalkNode(desugarExpr)
                            if (action.isStopNow()) {
                                return action
                            }
                        }
                    }
                }
            }
            if (let Some(lce) <- (node as LitConstExpr)) {
                collector.CollectLitConstExpr(ctx, lce, walker: walkerBox.value, buildTrie: buildTrie)
            } else if (let Some(macroDecl) <- (node as MacroExpandDecl)) {
                if (let Some(currentWalker) <- walkerBox.value) {
                    if (let Some(annotations) <- macroDecl.GetAnnotationsOrNone()) {
                        for (annotation in annotations) {
                            let action = currentWalker.WalkNode(annotation)
                            if (action.isStopNow()) {
                                return action
                            }
                        }
                    }
                }
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
                collector.CollectMacroExpandDecl(macroDecl)
            } else if (let Some(macroExpr) <- (node as MacroExpandExpr)) {
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
                collector.CollectMacroExpandExpr(macroExpr)
            } else if (let Some(macroParam) <- (node as MacroExpandParam)) {
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
                collector.CollectMacroExpandParam(macroParam)
            } else if (let Some(mainDecl) <- (node as MainDecl)) {
                collector.CollectMainDecl(ctx, mainDecl, walkerBox.value.getOrThrow(), buildTrie: buildTrie)
                return VisitAction.SKIP_CHILDREN
            } else if (let Some(enumDecl) <- (node as EnumDecl)) {
                // C++ src/Sema/Collector.cpp:180-214 Collector::CollectEnumDecl.
                if (enumDecl.scopeLevel != 0u32) {
                    DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_type_must_toplevel, enumDecl, arguments: ["enum"]).Emit()
                }
                let currentWalker = walkerBox.value.getOrThrow()
                if (let Some(annotations) <- enumDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        if (currentWalker.WalkNode(annotation).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                }
                collector.AddSymbol(ctx, enumDecl, buildTrie: buildTrie)
                if (let Some(generic) <- enumDecl.generic) {
                    for (typeParameter in generic.typeParameters) {
                        typeParameter.outerDecl = Some(enumDecl)
                        if (currentWalker.WalkNode(typeParameter).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                    for (constraint in generic.genericConstraints) {
                        if (currentWalker.WalkNode(constraint).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                }
                for (inheritedType in enumDecl.inheritedTypes) {
                    if (currentWalker.WalkNode(inheritedType).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                }
                collector.AddSymbol(ctx, enumDecl.bodyScope.getOrThrow(), buildTrie: buildTrie)
                for (constructor in enumDecl.constructors) {
                    if (let Some(funcDecl) <- (constructor as FuncDecl)) {
                        funcDecl.funcBody.getOrThrow().parentEnum = Some(enumDecl)
                    }
                    if (currentWalker.WalkNode(constructor).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                }
                for (member in enumDecl.members) {
                    if (currentWalker.WalkNode(member).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                    if (let Some(funcDecl) <- (member as FuncDecl)) {
                        funcDecl.funcBody.getOrThrow().parentEnum = Some(enumDecl)
                    }
                }
                return VisitAction.SKIP_CHILDREN
            } else if (let Some(extendDecl) <- (node as ExtendDecl)) {
                if (extendDecl.scopeLevel != 0u32) {
                    DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_type_must_toplevel, extendDecl, arguments: ["extend"]).Emit()
                }
                let currentWalker = walkerBox.value.getOrThrow()
                if (let Some(annotations) <- extendDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        if (currentWalker.WalkNode(annotation).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                }
                collector.AddSymbol(ctx, extendDecl, buildTrie: buildTrie)
                if (let Some(generic) <- extendDecl.generic) {
                    for (typeParameter in generic.typeParameters) {
                        typeParameter.outerDecl = Some(extendDecl)
                        if (currentWalker.WalkNode(typeParameter).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                    for (constraint in generic.genericConstraints) {
                        if (currentWalker.WalkNode(constraint).isStopNow()) {
                            return VisitAction.STOP_NOW
                        }
                    }
                }
                if (let Some(extendedType) <- extendDecl.extendedType) {
                    if (currentWalker.WalkNode(extendedType).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                }
                for (inheritedType in extendDecl.inheritedTypes) {
                    if (currentWalker.WalkNode(inheritedType).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                }
                collector.AddSymbol(ctx, extendDecl.bodyScope.getOrThrow(), buildTrie: buildTrie)
                for (member in extendDecl.members) {
                    if (currentWalker.WalkNode(member).isStopNow()) {
                        return VisitAction.STOP_NOW
                    }
                }
                return VisitAction.SKIP_CHILDREN
            } else if (let Some(macroDecl) <- (node as MacroDecl)) {
                // Faithful port of C++ Collector::BuildSymbolTable MACRO_DECL case
                // (src/Sema/Collector.cpp:770-776). DesugarMacroDecl rewrites a macro
                // definition into a companion FuncDecl (macroDecl.desugarDecl) carrying the
                // same identifier and the moved funcBody. Only that desugar must contribute a
                // symbol: adding one for the MacroDecl node itself would register the macro
                // name twice (macro node + desugar) and make PreCheck.CheckRedefinition report
                // a false redefinition of the macro against its own desugar. Collect only the
                // desugar by descending into it; when no desugar exists, collect nothing.
                if (macroDecl.desugarDecl.isNone()) {
                    return VisitAction.SKIP_CHILDREN
                }
            } else if (node is VarWithPatternDecl || node is PropDecl) {
                let annotatedDecl = (node as Decl).getOrThrow()
                let currentWalker = walkerBox.value.getOrThrow()
                if (let Some(annotations) <- annotatedDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        if (currentWalker.WalkNode(annotation).isStopNow()) { return VisitAction.STOP_NOW }
                    }
                }
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
            } else if (let Some(syncExpr) <- (node as SynchronizedExpr)) {
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
                if (let Some(currentWalker2) <- walkerBox.value) {
                    if (let Some(mutex) <- syncExpr.mutex) {
                        let action = currentWalker2.WalkNode(mutex)
                        if (action.isStopNow()) {
                            return action
                        }
                    }
                    if (let Some(desugarExpr) <- syncExpr.desugarExpr) {
                        let action = currentWalker2.WalkNode(desugarExpr)
                        if (action.isStopNow()) {
                            return action
                        }
                    }
                }
                return VisitAction.SKIP_CHILDREN
            } else {
                collector.AddSymbol(ctx, node, buildTrie: buildTrie)
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: visitPost, walkExprDesugar: false)
        walkerBox.value = Some(walker)
        let _ = walker.Walk()
        ctx.searcher.InvalidateCache()
    }

    public func UpdatePosLimit(pkg: Package): Unit {
        let fileIdMax = Box<UInt64>(0u64)
        let lineNumMax = Box<Int64>(0)
        let columnNumMax = Box<Int64>(0)
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (node.begin.fileID > fileIdMax.value) {
                fileIdMax.value = node.begin.fileID
            }
            if (node.end.fileID > fileIdMax.value) {
                fileIdMax.value = node.end.fileID
            }
            if (node.begin.line > lineNumMax.value) {
                lineNumMax.value = node.begin.line
            }
            if (node.end.line > lineNumMax.value) {
                lineNumMax.value = node.end.line
            }
            if (node.begin.column > columnNumMax.value) {
                columnNumMax.value = node.begin.column
            }
            if (node.end.column > columnNumMax.value) {
                columnNumMax.value = node.end.column
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        PosSearchApi.UpdatePosLimit(fileIdMax.value, lineNumMax.value, columnNumMax.value)
    }

    public func Collect(pkg: Package): Unit {
        for (file in pkg.files) {
            for (decl in file.decls) {
                collectDecl(decl)
            }
        }
    }

    private func collectDecl(decl: Decl): Unit {
        decls.add(decl)
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            for (constructor in enumDecl.constructors) {
                collectDecl(constructor)
            }
        }
        for (member in decl.GetMemberDecls()) {
            collectDecl(member)
        }
    }

    private func AddSymbol(ctx: ASTContext, node: Node, buildTrie!: Bool = true): Unit {
        if (let Some(callExpr) <- (node as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                SetIsNotAlone(baseFunc)
            }
        } else if (let Some(memberAccess) <- (node as MemberAccess)) {
            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                SetReceiverIsNotAlone(baseExpr)
            }
        } else if (let Some(subscriptExpr) <- (node as SubscriptExpr)) {
            if (let Some(baseExpr2) <- subscriptExpr.baseExpr) {
                SetIsNotAlone(baseExpr2)
            }
        } else if (let Some(assignExpr) <- (node as AssignExpr)) {
            if ((let None <- assignExpr.desugarExpr) && (let Some(leftValue) <- assignExpr.leftValue)) {
                leftValue.EnableAttr(Attribute.LEFT_VALUE)
            }
        } else if (let Some(asmExpr) <- (node as InlineAsmExpr)) {
            for (op in asmExpr.operands) {
                if ((op.kind == AsmOperandKind.OUT || op.kind == AsmOperandKind.LATEOUT || op.isSplitInOut) &&
                    let Some(outE) <- op.outExpr) {
                    outE.EnableAttr(Attribute.LEFT_VALUE)
                }
                if (op.kind == AsmOperandKind.SYM && let Some(symE) <- op.inExpr) {
                    SetIsNotAlone(symE)
                }
            }
        } else if (let Some(gasmDecl) <- (node as GlobalAsmDecl)) {
            for (op in gasmDecl.operands) {
                if (op.kind == AsmOperandKind.SYM && let Some(symE) <- op.inExpr) {
                    SetIsNotAlone(symE)
                }
            }
        }
        if (let Some(decl) <- (node as Decl)) {
            if (decl.fullPackageName.isEmpty()) {
                decl.fullPackageName = ctx.fullPackageName
            }
        }
        let scopeName = if (node.scopeName.isEmpty()) { TOPLEVEL_SCOPE_NAME } else { node.scopeName }
        let fileHash = if (let Some(file) <- node.curFile) { file.fileHash } else { 0u64 }
        let symbol = Symbol(fileHash, SymbolName(node), node, node.scopeLevel, scopeName)
        node.symbol = Some(symbol)
        ctx.symbolTable.add(symbol)
        ctx.invertedIndex.Index(symbol, withTrie: buildTrie)
    }

    private func CollectLitConstExpr(ctx: ASTContext, lce: LitConstExpr, walker!: Option<Walker> = None,
        buildTrie!: Bool = true): Unit {
        if (let Some(refName) <- StringLiteralRefName(lce.kind)) {
            if (let None <- lce.ref) {
                let refType = RefType()
                refType.begin = lce.begin
                refType.ref.identifier = SrcIdentifier(refName)
                refType.EnableAttr(Attribute.COMPILER_ADD)
                refType.EnableAttr(Attribute.IN_CORE)
                lce.ref = Some(refType)
                AddSymbol(ctx, refType, buildTrie: buildTrie)
            }
        }
        if (let Some(siExpr) <- lce.siExpr) {
            if (let Some(currentWalker) <- walker) {
                let _ = currentWalker.WalkNode(siExpr)
            }
        }
        AddSymbol(ctx, lce, buildTrie: buildTrie)
    }

    private func CollectMacroExpandDecl(med: MacroExpandDecl): Unit {
        if (let Some(decl) <- med.invocation.decl) {
            WalkMacroCall(med, decl)
        }
    }

    private func CollectMacroExpandExpr(mee: MacroExpandExpr): Unit {
        if (let Some(decl) <- mee.invocation.decl) {
            WalkMacroCall(mee, decl)
        }
    }

    private func CollectMacroExpandParam(mep: MacroExpandParam): Unit {
        if (let Some(decl) <- mep.invocation.decl) {
            WalkMacroCall(mep, decl)
        }
    }

    private func CollectMainDecl(ctx: ASTContext, md: MainDecl, walker: Walker, buildTrie!: Bool = true): Unit {
        if (let Some(desugarDecl) <- md.desugarDecl) {
            let _ = walker.WalkNode(desugarDecl)
            return
        }
        if (let Some(annotations) <- md.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                let _ = walker.WalkNode(annotation)
            }
        }
        AddSymbol(ctx, md, buildTrie: buildTrie)
        if (let Some(body) <- md.funcBody) {
            let _ = walker.WalkNode(body)
        }
    }

    private func StringLiteralRefName(kind: LitConstKind): Option<String> {
        if (kind == LitConstKind.STRING) {
            return Some("String")
        }
        if (kind == LitConstKind.JSTRING) {
            return Some("JString")
        }
        return None
    }

    private func SetCurrentScope(ctx: ASTContext, node: Node): Unit {
        node.scopeName = ctx.currentScopeName
        node.scopeLevel = ctx.currentScopeLevel
    }

    private func SetScopeGate(ctx: ASTContext, node: Node): Unit {
        node.scopeName = scopeManager.CalcScopeGateName(ctx)
        node.scopeLevel = ctx.currentScopeLevel
    }

    private func AssignPackageScopes(ctx: ASTContext, pkg: Package): Unit {
        pkg.scopeName = TOPLEVEL_SCOPE_NAME
        pkg.scopeLevel = 0u32
        for (file in pkg.files) {
            AssignFileScopes(ctx, file)
        }
    }

    private func AssignFileScopes(ctx: ASTContext, file: File): Unit {
        file.scopeName = TOPLEVEL_SCOPE_NAME
        file.scopeLevel = 0u32
        var idx: Int64 = 0
        while (idx < file.decls.size) {
            AssignNode(ctx, file.decls[idx])
            idx++
        }
        if (enableMacroInLsp) {
            scopeManager.InitializeScope(ctx)
            for (macroCall in file.originalMacroCallNodes) {
                AssignNode(ctx, macroCall)
            }
            scopeManager.FinalizeScope(ctx)
        }
    }

    private func AssignPlainSubtree(ctx: ASTContext, root: Node): Unit {
        let walker = Walker(root, visitPre: { node: Node =>
            if (!refEq(node, root) && AssignDispatchedNode(ctx, node)) {
                return VisitAction.SKIP_CHILDREN
            }
            SetCurrentScope(ctx, node)
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    private func AssignBlockContents(ctx: ASTContext, block: Block): Unit {
        SetCurrentScope(ctx, block)
        for (child in block.body) {
            AssignNode(ctx, child)
        }
    }

    private func AssignFuncBody(ctx: ASTContext, fb: FuncBody): Unit {
        SetScopeGate(ctx, fb)
        if (let Some(generic) <- fb.generic) {
            AssignGeneric(ctx, generic)
        }
        scopeManager.InitializeScope(ctx)
        for (paramList in fb.paramLists) {
            SetCurrentScope(ctx, paramList)
            for (param in paramList.params) {
                AssignNode(ctx, param)
            }
        }
        if (let Some(retType) <- fb.retType) {
            AssignNode(ctx, retType)
        }
        if (let Some(body) <- fb.body) {
            AssignBlockContents(ctx, body)
        }
        for (captured in fb.capturedVars) {
            AssignNode(ctx, captured)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignGeneric(ctx: ASTContext, generic: Generic): Unit {
        SetCurrentScope(ctx, generic)
        for (param in generic.typeParameters) {
            SetScopeGate(ctx, param)
        }
        for (constraint in generic.genericConstraints) {
            SetCurrentScope(ctx, constraint)
            if (let Some(refType) <- constraint.refType) {
                AssignNode(ctx, refType)
            }
            for (upperBound in constraint.upperBounds) {
                AssignNode(ctx, upperBound)
            }
        }
    }

    private func AssignClassBody(ctx: ASTContext, body: ClassBody): Unit {
        SetScopeGate(ctx, body)
        scopeManager.InitializeScope(ctx)
        for (decl in body.decls) {
            decl.EnableAttr(Attribute.IN_CLASSLIKE)
            AssignNode(ctx, decl)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignStructBody(ctx: ASTContext, body: StructBody): Unit {
        SetScopeGate(ctx, body)
        scopeManager.InitializeScope(ctx)
        for (decl in body.decls) {
            AssignNode(ctx, decl)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignInterfaceBody(ctx: ASTContext, body: InterfaceBody): Unit {
        SetScopeGate(ctx, body)
        scopeManager.InitializeScope(ctx)
        for (decl in body.decls) {
            AssignNode(ctx, decl)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignClassDecl(ctx: ASTContext, cd: ClassDecl): Unit {
        if (let Some(annotations) <- cd.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, cd)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- cd.generic) {
            AssignGeneric(ctx, generic)
        }
        for (inheritedType in cd.inheritedTypes) {
            AssignNode(ctx, inheritedType)
        }
        if (let Some(body) <- cd.body) {
            AssignClassBody(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignStructDecl(ctx: ASTContext, sd: StructDecl): Unit {
        if (let Some(annotations) <- sd.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, sd)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- sd.generic) {
            AssignGeneric(ctx, generic)
        }
        for (inheritedType in sd.inheritedTypes) {
            AssignNode(ctx, inheritedType)
        }
        if (let Some(body) <- sd.body) {
            AssignStructBody(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignInterfaceDecl(ctx: ASTContext, id: InterfaceDecl): Unit {
        if (let Some(annotations) <- id.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, id)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- id.generic) {
            AssignGeneric(ctx, generic)
        }
        for (inheritedType in id.inheritedTypes) {
            AssignNode(ctx, inheritedType)
        }
        if (let Some(body) <- id.body) {
            AssignInterfaceBody(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignEnumDecl(ctx: ASTContext, ed: EnumDecl): Unit {
        if (let Some(annotations) <- ed.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, ed)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- ed.generic) {
            AssignGeneric(ctx, generic)
        }
        for (inheritedType in ed.inheritedTypes) {
            AssignNode(ctx, inheritedType)
        }
        let bodyScope = ed.bodyScope ?? DummyBody()
        bodyScope.curFile = ed.curFile
        ed.bodyScope = Some(bodyScope)
        SetScopeGate(ctx, bodyScope)
        scopeManager.InitializeScope(ctx)
        for (ctor in ed.constructors) {
            if (let Some(fd) <- (ctor as FuncDecl)) {
                if (let Some(funcBody) <- fd.funcBody) {
                    funcBody.parentEnum = Some(ed)
                }
            }
            AssignNode(ctx, ctor)
        }
        for (member in ed.members) {
            AssignNode(ctx, member)
            if (let Some(fd2) <- (member as FuncDecl)) {
                if (let Some(funcBody2) <- fd2.funcBody) {
                    funcBody2.parentEnum = Some(ed)
                }
            }
        }
        scopeManager.FinalizeScope(ctx)
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignExtendDecl(ctx: ASTContext, ed: ExtendDecl): Unit {
        if (let Some(annotations) <- ed.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, ed)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- ed.generic) {
            AssignGeneric(ctx, generic)
        }
        if (let Some(extendedType) <- ed.extendedType) {
            AssignNode(ctx, extendedType)
        }
        for (inheritedType in ed.inheritedTypes) {
            AssignNode(ctx, inheritedType)
        }
        let bodyScope = ed.bodyScope ?? DummyBody()
        bodyScope.curFile = ed.curFile
        ed.bodyScope = Some(bodyScope)
        SetScopeGate(ctx, bodyScope)
        scopeManager.InitializeScope(ctx)
        for (member in ed.members) {
            AssignNode(ctx, member)
        }
        scopeManager.FinalizeScope(ctx)
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignTypeAliasDecl(ctx: ASTContext, tad: TypeAliasDecl): Unit {
        SetScopeGate(ctx, tad)
        scopeManager.InitializeScope(ctx)
        if (let Some(generic) <- tad.generic) {
            AssignGeneric(ctx, generic)
        }
        if (let Some(typeNode) <- tad.typeNode) {
            AssignNode(ctx, typeNode)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignFuncDecl(ctx: ASTContext, fd: FuncDecl): Unit {
        if (let Some(annotations) <- fd.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, fd)
        if (let Some(body) <- fd.funcBody) {
            scopeManager.InitializeScope(ctx)
            body.funcDecl = Some(fd)
            AssignFuncBody(ctx, body)
            scopeManager.FinalizeScope(ctx)
        }
    }

    private func AssignMainDecl(ctx: ASTContext, md: MainDecl): Unit {
        if (let Some(desugarDecl) <- md.desugarDecl) {
            AssignNode(ctx, desugarDecl)
            return
        }
        if (let Some(annotations) <- md.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        SetScopeGate(ctx, md)
        if (let Some(body) <- md.funcBody) {
            scopeManager.InitializeScope(ctx)
            AssignFuncBody(ctx, body)
            scopeManager.FinalizeScope(ctx)
        }
    }

    private func SetPropAccessorContext(propDecl: PropDecl, accessor: FuncDecl): Unit {
        accessor.identifierForLsp = accessor.identifier.Val()
        if (accessor.isGetter && accessor.identifier.Val() == "get") {
            accessor.identifier = SrcIdentifier("$${propDecl.identifier.Val()}get", accessor.identifier.Begin(),
                accessor.identifier.End(), accessor.identifier.IsRaw())
        } else if (accessor.isSetter && accessor.identifier.Val() == "set") {
            accessor.identifier = SrcIdentifier("$${propDecl.identifier.Val()}set", accessor.identifier.Begin(),
                accessor.identifier.End(), accessor.identifier.IsRaw())
        }
        accessor.propDecl = propDecl
        // The setter parameter carries the property value, so it has the property mode unless its
        // type states a modal. Type checking gives it a clone of the property type without one, so
        // mark the parameter and let CallSiteMode read the mode from it.
        if (accessor.isSetter && (let Some(body) <- accessor.funcBody) && !body.paramLists.isEmpty() &&
            !body.paramLists[0].params.isEmpty() &&
            (body.paramLists[0].params[0].typeNode.map({ t => t.modal.isNone() }) ?? true)) {
            let value = body.paramLists[0].params[0]
            value.resolvedMode = PropertyMode(propDecl)
            value.isPropSetterValue = true
        }
        if (let Some(outer) <- propDecl.outerDecl) {
            accessor.outerDecl = outer
            if (let Some(body) <- accessor.funcBody) {
                if (let Some(classLike) <- (outer as ClassLikeDecl)) {
                    body.parentClassLike = classLike
                } else if (let Some(structDecl) <- (outer as StructDecl)) {
                    body.parentStruct = structDecl
                } else if (let Some(enumDecl) <- (outer as EnumDecl)) {
                    body.parentEnum = enumDecl
                }
            }
        }
    }

    private func AssignPropDecl(ctx: ASTContext, pd: PropDecl): Unit {
        AssignVarDecl(ctx, pd)
        for (setter in pd.setters) {
            SetPropAccessorContext(pd, setter)
            AssignNode(ctx, setter)
        }
        for (getter in pd.getters) {
            SetPropAccessorContext(pd, getter)
            AssignNode(ctx, getter)
        }
    }

    private func AssignVarDecl(ctx: ASTContext, vd: VarDeclAbstract): Unit {
        SetCurrentScope(ctx, vd)
        if (let Some(annotations) <- vd.GetAnnotationsOrNone()) {
            for (annotation in annotations) { AssignNode(ctx, annotation) }
        }
        if (let Some(typeNode) <- vd.typeNode) {
            AssignNode(ctx, typeNode)
        }
        if (let Some(initializer) <- vd.initializer) {
            AssignNode(ctx, initializer)
        }
    }

    private func AssignVarWithPatternDecl(ctx: ASTContext, vpd: VarWithPatternDecl): Unit {
        SetCurrentScope(ctx, vpd)
        if (let Some(annotations) <- vpd.GetAnnotationsOrNone()) {
            for (annotation in annotations) { AssignNode(ctx, annotation) }
        }
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            AssignNode(ctx, pattern)
        }
        if (let Some(typeNode) <- vpd.typeNode) {
            AssignNode(ctx, typeNode)
        }
        if (let Some(initializer) <- vpd.initializer) {
            AssignNode(ctx, initializer)
        }
    }

    private func AssignFuncParam(ctx: ASTContext, fp: FuncParam): Unit {
        SetCurrentScope(ctx, fp)
        if (let Some(annotations) <- fp.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                AssignNode(ctx, annotation)
            }
        }
        if (let Some(typeNode) <- fp.typeNode) {
            AssignNode(ctx, typeNode)
        }
        if (let Some(assign) <- fp.assignment) {
            AssignNode(ctx, assign)
        }
        if (let Some(desugarDecl) <- fp.desugarDecl) {
            AssignNode(ctx, desugarDecl)
        }
    }

    private func AssignBlock(ctx: ASTContext, block: Block): Unit {
        SetScopeGate(ctx, block)
        scopeManager.InitializeScope(ctx)
        for (child in block.body) {
            AssignNode(ctx, child)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func CollectCondition(ctx: ASTContext, e: Expr): Unit {
        if (let Some(letPattern) <- (e as LetPatternDestructor)) {
            if (let Some(initializer) <- letPattern.initializer) {
                AssignNode(ctx, initializer)
            }
            SetCurrentScope(ctx, letPattern)
            for (pattern in letPattern.patterns) {
                AssignNode(ctx, pattern)
            }
            return
        }

        if (let Some(paren) <- (e as ParenExpr)) {
            SetCurrentScope(ctx, paren)
            if (let Some(inner) <- paren.expr) {
                CollectCondition(ctx, inner)
            }
            return
        }

        if (let Some(binop) <- (e as BinaryExpr)) {
            if (binop.op == TokenKind.AND || binop.op == TokenKind.OR) {
                SetCurrentScope(ctx, binop)
                if (let Some(leftExpr) <- binop.leftExpr) {
                    CollectCondition(ctx, leftExpr)
                }
                if (let Some(rightExpr) <- binop.rightExpr) {
                    CollectCondition(ctx, rightExpr)
                }
                return
            }
        }

        AssignNode(ctx, e)
    }

    private func AssignIfExpr(ctx: ASTContext, ie: IfExpr): Unit {
        SetScopeGate(ctx, ie)
        scopeManager.InitializeScope(ctx)
        if (let Some(cond) <- ie.condExpr) {
            CollectCondition(ctx, cond)
        }
        if (let Some(thenBody) <- ie.thenBody) {
            AssignBlockContents(ctx, thenBody)
        }
        scopeManager.FinalizeScope(ctx)
        if (ie.hasElse) {
            if (let Some(elseBody) <- ie.elseBody) {
                AssignNode(ctx, elseBody)
            }
        }
    }

    private func AssignForInExpr(ctx: ASTContext, fie: ForInExpr): Unit {
        if (let Some(inExpr) <- fie.inExpression) {
            AssignNode(ctx, inExpr)
        }
        SetScopeGate(ctx, fie)
        scopeManager.InitializeScope(ctx)
        if (let Some(pattern) <- fie.pattern) {
            AssignNode(ctx, pattern)
        }
        if (let Some(pattern) <- fie.patternInDesugarExpr) {
            AssignNode(ctx, pattern)
        }
        if (let Some(guard) <- fie.patternGuard) {
            AssignNode(ctx, guard)
        }
        if (let Some(body) <- fie.body) {
            AssignBlockContents(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignWhileExpr(ctx: ASTContext, we: WhileExpr): Unit {
        SetScopeGate(ctx, we)
        scopeManager.InitializeScope(ctx)
        if (let Some(cond) <- we.condExpr) {
            CollectCondition(ctx, cond)
        }
        if (let Some(body) <- we.body) {
            AssignBlockContents(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignDoWhileExpr(ctx: ASTContext, dwe: DoWhileExpr): Unit {
        SetScopeGate(ctx, dwe)
        scopeManager.InitializeScope(ctx)
        if (let Some(cond) <- dwe.condExpr) {
            AssignNode(ctx, cond)
        }
        if (let Some(body) <- dwe.body) {
            AssignNode(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignLambdaExpr(ctx: ASTContext, le: LambdaExpr): Unit {
        SetScopeGate(ctx, le)
        scopeManager.InitializeScope(ctx)
        if (let Some(body) <- le.funcBody) {
            AssignFuncBody(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignMatchExpr(ctx: ASTContext, me: MatchExpr): Unit {
        SetCurrentScope(ctx, me)
        if (let Some(selector) <- me.selector) {
            AssignNode(ctx, selector)
        }
        for (matchCase in me.matchCases) {
            AssignNode(ctx, matchCase)
        }
        for (matchCaseOther in me.matchCaseOthers) {
            AssignNode(ctx, matchCaseOther)
        }
    }

    private func AssignMatchCase(ctx: ASTContext, mc: MatchCase): Unit {
        SetScopeGate(ctx, mc)
        scopeManager.InitializeScope(ctx)
        for (pattern in mc.patterns) {
            AssignNode(ctx, pattern)
        }
        if (let Some(guard) <- mc.patternGuard) {
            AssignNode(ctx, guard)
        }
        if (let Some(body) <- mc.exprOrDecls) {
            AssignBlockContents(ctx, body)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignMatchCaseOther(ctx: ASTContext, mco: MatchCaseOther): Unit {
        SetCurrentScope(ctx, mco)
        if (let Some(matchExpr) <- mco.matchExpr) {
            AssignNode(ctx, matchExpr)
        }
        if (let Some(body) <- mco.exprOrDecls) {
            AssignNode(ctx, body)
        }
    }

    private func AssignTryExpr(ctx: ASTContext, te: TryExpr): Unit {
        SetScopeGate(ctx, te)
        scopeManager.InitializeScope(ctx)
        for (resource in te.resourceSpec) {
            AssignNode(ctx, resource)
        }
        if (let Some(tryBlock) <- te.tryBlock) {
            AssignBlockContents(ctx, tryBlock)
        }
        scopeManager.FinalizeScope(ctx)
        if (!te.handlers.isEmpty()) {
            if (let Some(tryLambda) <- te.tryLambda) {
                AssignNode(ctx, tryLambda)
            }
            if (let Some(finallyLambda) <- te.finallyLambda) {
                AssignNode(ctx, finallyLambda)
            }
        }
        var catchIdx: Int64 = 0
        while (catchIdx < te.catchBlocks.size) {
            let catchBlock = te.catchBlocks[catchIdx]
            SetScopeGate(ctx, catchBlock)
            scopeManager.InitializeScope(ctx)
            if (catchIdx < te.catchPatterns.size) {
                AssignNode(ctx, te.catchPatterns[catchIdx])
            }
            for (child in catchBlock.body) {
                AssignNode(ctx, child)
            }
            scopeManager.FinalizeScope(ctx)
            catchIdx++
        }
        for (handler in te.handlers) {
            if (let Some(block) <- handler.block) {
                SetScopeGate(ctx, block)
                scopeManager.InitializeScope(ctx)
                if (let Some(pattern) <- handler.commandPattern) {
                    AssignNode(ctx, pattern)
                }
                for (child in block.body) {
                    AssignNode(ctx, child)
                }
                scopeManager.FinalizeScope(ctx)
            }
            if (let Some(lambda) <- handler.desugaredLambda) {
                AssignNode(ctx, lambda)
            }
        }
        if (let Some(finallyBlock) <- te.finallyBlock) {
            AssignNode(ctx, finallyBlock)
        }
    }

    private func AssignSynchronizedExpr(ctx: ASTContext, se: SynchronizedExpr): Unit {
        SetScopeGate(ctx, se)
        scopeManager.InitializeScope(ctx)
        if (let Some(mutex) <- se.mutex) {
            AssignNode(ctx, mutex)
        }
        if (let Some(desugarExpr) <- se.desugarExpr) {
            AssignNode(ctx, desugarExpr)
        }
        scopeManager.FinalizeScope(ctx)
    }

    private func AssignDispatchedNode(ctx: ASTContext, node: Node): Bool {
        match (node.astKind) {
            case ASTKind.MACRO_EXPAND_DECL =>
                let macroDecl = (node as MacroExpandDecl) ?? return false;
                if (let Some(annotations) <- macroDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        AssignNode(ctx, annotation)
                    }
                }
                SetCurrentScope(ctx, macroDecl)
                if (let Some(decl) <- macroDecl.invocation.decl) {
                    scopeManager.InitializeScope(ctx)
                    AssignNode(ctx, decl)
                    scopeManager.FinalizeScope(ctx)
                }
                return true
            case ASTKind.MACRO_EXPAND_EXPR =>
                let macroExpr = (node as MacroExpandExpr) ?? return false;
                SetCurrentScope(ctx, macroExpr)
                if (let Some(decl) <- macroExpr.invocation.decl) {
                    scopeManager.InitializeScope(ctx)
                    AssignNode(ctx, decl)
                    scopeManager.FinalizeScope(ctx)
                }
                return true
            case ASTKind.MACRO_EXPAND_PARAM =>
                let macroParam = (node as MacroExpandParam) ?? return false;
                SetCurrentScope(ctx, macroParam)
                if (let Some(decl) <- macroParam.invocation.decl) {
                    scopeManager.InitializeScope(ctx)
                    AssignNode(ctx, decl)
                    scopeManager.FinalizeScope(ctx)
                }
                return true
            case ASTKind.BUILTIN_DECL =>
                let builtInDecl = (node as BuiltInDecl) ?? return false;
                SetScopeGate(ctx, builtInDecl)
                if (let Some(generic) <- builtInDecl.generic) {
                    scopeManager.InitializeScope(ctx)
                    AssignGeneric(ctx, generic)
                    scopeManager.FinalizeScope(ctx)
                }
                return true
            case ASTKind.CLASS_DECL =>
                let classDecl = (node as ClassDecl) ?? return false;
                AssignClassDecl(ctx, classDecl)
                return true
            case ASTKind.STRUCT_DECL =>
                let structDecl = (node as StructDecl) ?? return false;
                AssignStructDecl(ctx, structDecl)
                return true
            case ASTKind.INTERFACE_DECL =>
                let interfaceDecl = (node as InterfaceDecl) ?? return false;
                AssignInterfaceDecl(ctx, interfaceDecl)
                return true
            case ASTKind.ENUM_DECL =>
                let enumDecl = (node as EnumDecl) ?? return false;
                AssignEnumDecl(ctx, enumDecl)
                return true
            case ASTKind.EXTEND_DECL =>
                let extendDecl = (node as ExtendDecl) ?? return false;
                AssignExtendDecl(ctx, extendDecl)
                return true
            case ASTKind.TYPE_ALIAS_DECL =>
                let typeAlias = (node as TypeAliasDecl) ?? return false;
                AssignTypeAliasDecl(ctx, typeAlias)
                return true
            case ASTKind.PRIMARY_CTOR_DECL =>
                let primaryCtorDecl = (node as PrimaryCtorDecl) ?? return false;
                if (let Some(annotations) <- primaryCtorDecl.GetAnnotationsOrNone()) {
                    for (annotation in annotations) {
                        AssignNode(ctx, annotation)
                    }
                }
                SetScopeGate(ctx, primaryCtorDecl)
                scopeManager.InitializeScope(ctx)
                if (let Some(funcBody) <- primaryCtorDecl.funcBody) {
                    AssignFuncBody(ctx, funcBody)
                }
                scopeManager.FinalizeScope(ctx)
                return true
            case ASTKind.FUNC_DECL =>
                let funcDecl = (node as FuncDecl) ?? return false;
                AssignFuncDecl(ctx, funcDecl)
                return true
            case ASTKind.MAIN_DECL =>
                let mainDecl = (node as MainDecl) ?? return false;
                AssignMainDecl(ctx, mainDecl)
                return true
            case ASTKind.FUNC_BODY =>
                let funcBody = (node as FuncBody) ?? return false;
                AssignFuncBody(ctx, funcBody)
                return true
            case ASTKind.FUNC_PARAM =>
                let funcParam = (node as FuncParam) ?? return false;
                AssignFuncParam(ctx, funcParam)
                return true
            case ASTKind.VAR_WITH_PATTERN_DECL =>
                let varWithPattern = (node as VarWithPatternDecl) ?? return false;
                AssignVarWithPatternDecl(ctx, varWithPattern)
                return true
            case ASTKind.PROP_DECL =>
                let propDecl = (node as PropDecl) ?? return false;
                AssignPropDecl(ctx, propDecl)
                return true
            case ASTKind.VAR_DECL =>
                let varDecl = (node as VarDeclAbstract) ?? return false;
                AssignVarDecl(ctx, varDecl)
                return true
            case ASTKind.BLOCK =>
                let block = (node as Block) ?? return false;
                AssignBlock(ctx, block)
                return true
            case ASTKind.IF_EXPR =>
                let ifExpr = (node as IfExpr) ?? return false;
                AssignIfExpr(ctx, ifExpr)
                return true
            case ASTKind.FOR_IN_EXPR =>
                let forInExpr = (node as ForInExpr) ?? return false;
                AssignForInExpr(ctx, forInExpr)
                return true
            case ASTKind.WHILE_EXPR =>
                let whileExpr = (node as WhileExpr) ?? return false;
                AssignWhileExpr(ctx, whileExpr)
                return true
            case ASTKind.DO_WHILE_EXPR =>
                let doWhileExpr = (node as DoWhileExpr) ?? return false;
                AssignDoWhileExpr(ctx, doWhileExpr)
                return true
            case ASTKind.LAMBDA_EXPR =>
                let lambdaExpr = (node as LambdaExpr) ?? return false;
                AssignLambdaExpr(ctx, lambdaExpr)
                return true
            case ASTKind.MATCH_EXPR =>
                let matchExpr = (node as MatchExpr) ?? return false;
                AssignMatchExpr(ctx, matchExpr)
                return true
            case ASTKind.MATCH_CASE =>
                let matchCase = (node as MatchCase) ?? return false;
                AssignMatchCase(ctx, matchCase)
                return true
            case ASTKind.MATCH_CASE_OTHER =>
                let matchCaseOther = (node as MatchCaseOther) ?? return false;
                AssignMatchCaseOther(ctx, matchCaseOther)
                return true
            case ASTKind.TRY_EXPR =>
                let tryExpr = (node as TryExpr) ?? return false;
                AssignTryExpr(ctx, tryExpr)
                return true
            case ASTKind.SYNCHRONIZED_EXPR =>
                let syncExpr = (node as SynchronizedExpr) ?? return false;
                AssignSynchronizedExpr(ctx, syncExpr)
                return true
            case _ => return false
        }
    }

    private func AssignNode(ctx: ASTContext, node: Node): Unit {
        if (AssignDispatchedNode(ctx, node)) {
            return
        }
        AssignPlainSubtree(ctx, node)
    }

    private func SymbolName(node: Node): String {
        if (let Some(pkg) <- (node as Package)) {
            return pkg.fullPackageName
        }
        if (let Some(file) <- (node as File)) {
            return if (!file.fileName.isEmpty()) { file.fileName } else { file.filePath }
        }
        if (let Some(macroDecl) <- (node as MacroExpandDecl)) {
            return macroDecl.invocation.macroCallDiagInfo.fullName
        }
        if (let Some(macroExpr) <- (node as MacroExpandExpr)) {
            return macroExpr.invocation.macroCallDiagInfo.fullName
        }
        if (let Some(macroParam) <- (node as MacroExpandParam)) {
            return macroParam.invocation.macroCallDiagInfo.fullName
        }
        if (let Some(decl) <- (node as Decl)) {
            return decl.identifier.Val()
        }
        if (let Some(refExpr) <- (node as RefExpr)) {
            return refExpr.ref.identifier.Val()
        }
        if (let Some(member) <- (node as MemberAccess)) {
            return member.field.Val()
        }
        if (let Some(refType) <- (node as RefType)) {
            return refType.ref.identifier.Val()
        }
        if (let Some(qualifiedType) <- (node as QualifiedType)) {
            return qualifiedType.field.Val()
        }
        if (let Some(primitiveType) <- (node as PrimitiveType)) {
            return primitiveType.str
        }
        if (let Some(varOrEnumPattern) <- (node as VarOrEnumPattern)) {
            return varOrEnumPattern.identifier.Val()
        }
        if (let Some(enumPattern) <- (node as EnumPattern)) {
            return enumPattern.GetIdentifier()
        }
        return ""
    }
}
