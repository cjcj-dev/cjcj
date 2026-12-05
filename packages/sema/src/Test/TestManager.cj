package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::modules.SemaImportManager
import cjcj::mangle.{BaseMangler}
import cjcj::sema.TypeManager
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::option.MockMode
import cjcj::utils.CJC_ASSERT
import cjcj::utils.UNITTEST_MOCK_INTERNAL_PACKAGE_NAME

private let MOCK_ON_COMPILATION_OPTION: String = "--mock=on"
private let TEST_COMPILATION_OPTION: String = "--test"

public func DeparenthesizeExpr(expr: Expr): Expr {
    if (let Some(parenExpr) <- (expr as ParenExpr)) {
        if (let Some(inner) <- parenExpr.expr) {
            return DeparenthesizeExpr(inner)
        }
    }
    return expr
}

public func IsAnyTypeParamUsedInTypeArgs(typeParams: ArrayList<GenericParamDecl>, typeArgs: ArrayList<Type>): Bool {
    for (typeParam in typeParams) {
        if (let Some(typeParamTy) <- typeParam.GetTy()) {
            for (typeArg in typeArgs) {
                if (let Some(typeArgTy) <- typeArg.GetTy()) {
                    if (typeArgTy.Contains(typeParamTy)) {
                        return true
                    }
                }
            }
        }
    }
    return false
}

public func IsLocalDecl(decl: Decl): Bool {
    let hasNominalOuter = if (let Some(outer) <- decl.outerDecl) { outer.IsNominalDecl() } else { false }
    return !hasNominalOuter && !decl.TestAttr(Attribute.GLOBAL)
}

public func ShouldHandleMockAnnotatedLambdaValue(target: Decl): Bool {
    let isInExtend = target.TestAttr(Attribute.IN_EXTEND)
    let isInInterfaceWithDefault = if (let Some(outer) <- target.outerDecl) {
        outer.astKind == ASTKind.INTERFACE_DECL && target.TestAttr(Attribute.DEFAULT)
    } else {
        false
    }
    return isInExtend || isInInterfaceWithDefault || target.IsStaticOrGlobal()
}

public func ArePackagesMockSupportConsistent(currentPackage: Package, importedPackage: Package): Bool {
    let isImportedSupportMock = importedPackage.TestAttr(Attribute.MOCK_SUPPORTED)
    if (!isImportedSupportMock) {
        return true
    }
    return currentPackage.TestAttr(Attribute.MOCK_SUPPORTED) && isImportedSupportMock
}

public func ShouldBeMarkedAsContainingMockCreationCall(callExpr: CallExpr, enclosingFunc: FuncDecl): Bool {
    if (let None <- callExpr.resolvedFunction) {
        return false
    }
    let resolvedFunc = callExpr.resolvedFunction.getOrThrow()
    if (let None <- resolvedFunc.funcBody) {
        return false
    }
    let resolvedBody = resolvedFunc.funcBody.getOrThrow()
    if (let None <- resolvedBody.generic) {
        return false
    }
    if (let None <- enclosingFunc.funcBody) {
        return false
    }
    let enclosingBody = enclosingFunc.funcBody.getOrThrow()
    if (let None <- enclosingBody.generic) {
        return false
    }
    if (!MockManager.IsMockCall(callExpr) && !resolvedFunc.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)) {
        return false
    }
    if (let Some(baseExpr) <- callExpr.baseFunc) {
        if (let Some(nameRefExpr) <- (baseExpr as NameReferenceExpr)) {
            let enclosingGeneric = enclosingBody.generic.getOrThrow()
            if (let Some(args) <- nameRefExpr.GetTypeArgumentsOrNone()) {
                return IsAnyTypeParamUsedInTypeArgs(enclosingGeneric.typeParameters, args)
            }
        }
    }
    return false
}

// C++: Sema/Test/TestManager.cpp:557-560.
public func IsMockAnnotedLambda(node: Node): Bool {
    return node.astKind == ASTKind.LAMBDA_EXPR && node.TestAttr(Attribute.MOCK_SUPPORTED)
}

// C++: Sema/Test/TestManager.cpp:404-427.
public func ShouldPrepareDecl(node: Node, pkg: Package): Bool {
    if (let None <- node.curFile) {
        return false
    }
    if (node.curFile.getOrThrow().curPackage.getOrThrow() != pkg) {
        if (let Some(decl) <- (node as Decl)) {
            if (let Some(genericDecl) <- decl.genericDecl) {
                if (genericDecl.TestAttr(Attribute.MOCK_SUPPORTED)) {
                    return true
                }
            }
        }
        return false
    } else if (let Some(decl) <- (node as Decl)) {
        if (decl.genericDecl.isSome()) {
            return false
        }
    }
    return MockUtils.CanMock(node)
}

private class MockUsageFoundBox {
    public var value: Bool = false
    public init() {}
}

private class GenericMockMarkState {
    public var changed: Bool = false
    public var enclosingGenericFunc: Option<FuncDecl> = None
    public init() {}
}

private func IsGenericFuncDecl(funcDecl: FuncDecl): Bool {
    if (let Some(body) <- funcDecl.funcBody) {
        if (let Some(_) <- body.generic) {
            return true
        }
    }
    return false
}

private func NeedsMockWalk(pkg: Package, imports: SemaImportManager, mockEnabled: Bool): Bool {
    return mockEnabled || pkg.TestAttr(Attribute.MOCK_SUPPORTED) ||
        pkg.fullPackageName == UNITTEST_MOCK_INTERNAL_PACKAGE_NAME ||
        imports.GetPackageDecl(UNITTEST_MOCK_INTERNAL_PACKAGE_NAME).isSome()
}

public func MarkMockCreationContainingGenericFuncsInPackage(pkg: Package,
    imports!: Option<SemaImportManager> = None, mockEnabled!: Bool = false): Unit {
    if ((let Some(manager) <- imports) && !NeedsMockWalk(pkg, manager, mockEnabled)) {
        return
    }
    var hasDeclsToCheckUsages = true
    while (hasDeclsToCheckUsages) {
        let state = GenericMockMarkState()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                if (IsGenericFuncDecl(funcDecl)) {
                    if (funcDecl.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)) {
                        return VisitAction.SKIP_CHILDREN
                    }
                    state.enclosingGenericFunc = Some(funcDecl)
                }
            }
            if (let Some(callExpr) <- (node as CallExpr)) {
                if (let Some(enclosingFunc) <- state.enclosingGenericFunc) {
                    if (ShouldBeMarkedAsContainingMockCreationCall(callExpr, enclosingFunc)) {
                        enclosingFunc.EnableAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)
                        state.changed = true
                    }
                }
            }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                if (IsGenericFuncDecl(funcDecl)) {
                    state.enclosingGenericFunc = None
                }
            }
            return VisitAction.KEEP_DECISION
        })
        let _ = walker.Walk()
        hasDeclsToCheckUsages = state.changed
    }
}

public func IsThereMockUsageInPackage(pkg: Package,
    imports!: Option<SemaImportManager> = None, mockEnabled!: Bool = false): Bool {
    if ((let Some(manager) <- imports) && !NeedsMockWalk(pkg, manager, mockEnabled)) {
        return false
    }
    let mockUsageFound = MockUsageFoundBox()
    let walker = Walker(pkg, visitPre: { node: Node =>
        if (let Some(callExpr) <- (node as CallExpr)) {
            if (callExpr.IsSamePackage(pkg)) {
                let markedResolved = if (let Some(resolvedFunc) <- callExpr.resolvedFunction) {
                    resolvedFunc.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)
                } else {
                    false
                }
                if (MockManager.IsMockCall(callExpr) || markedResolved) {
                    mockUsageFound.value = true
                    return VisitAction.STOP_NOW
                }
            }
        }
        if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
            if (lambdaExpr.IsSamePackage(pkg) && lambdaExpr.TestAttr(Attribute.MOCK_SUPPORTED)) {
                mockUsageFound.value = true
                return VisitAction.STOP_NOW
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
    return mockUsageFound.value
}

public class TestManager {
    private let ctx: MockContext = MockContext()
    private var mockUtils: Option<MockUtils> = None
    private var mockManager: Option<MockManager> = None
    private var mockSupportManager: Option<MockSupportManager> = None
    private var importManager: SemaImportManager
    private var typeManager: TypeManager
    private var diag: BasicDiagnosticEngine
    private var testEnabled: Bool = false
    private var mockMode: MockMode = MockMode.DEFAULT
    private var mockCompatibleIfNeeded: Bool = false
    private var mockCompatible: Bool = false
    private var exportForTest: Bool = false

    public init(importManager: SemaImportManager, typeManager: TypeManager, diag: BasicDiagnosticEngine,
        compilationOptions: OptionGlobalOptions) {
        this.importManager = importManager
        this.typeManager = typeManager
        this.diag = diag
        testEnabled = compilationOptions.enableCompileTest
        mockMode = compilationOptions.mock
        mockCompatibleIfNeeded = testEnabled && mockMode == MockMode.DEFAULT
        mockCompatible = mockCompatibleIfNeeded || mockMode == MockMode.ON
        exportForTest = compilationOptions.exportForTest
        // C++: Sema/Test/TestManager.cpp:74.
        mockUtils = Some(MockUtils(importManager, typeManager, ctx.mangler))
        if (mockCompatible) {
            mockSupportManager = Some(MockSupportManager(typeManager, mockUtils.getOrThrow()))
        }
        if (mockCompatible && testEnabled) {
            if (let Some(utils) <- mockUtils) {
                mockManager = Some(MockManager(importManager, typeManager, utils))
            }
        }
    }

    // Carried for surface parity with C++ TestManager::PreparePackageForTestIfNeeded; the C++
    // side also has no live caller in the compile pipeline (only an LSP/public entry), so this
    // is intentionally left unwired.
    public func PreparePackageForTestIfNeeded(pkg: Package): Unit {
        MarkMockCreationContainingGenericFuncsInPackage(pkg, imports: importManager, mockEnabled: mockMode == MockMode.ON)
        if (ShouldMarkMockSupported(pkg)) {
            MarkNodesMockSupported(pkg)
        }
        markGeneratedTestDecls(pkg)
    }

    public func MarkDeclsForTestIfNeeded(pkgs: ArrayList<Package>): Unit {
        HandleDeclsToExportForTest(pkgs)
        for (pkg in pkgs) {
            MarkMockCreationContainingGenericFuncsInPackage(pkg, imports: importManager, mockEnabled: mockMode == MockMode.ON)
            if (ShouldMarkMockSupported(pkg)) {
                MarkNodesMockSupported(pkg)
            }
            markGeneratedTestDecls(pkg)
        }
    }

    // C++: Sema/Test/TestManager.cpp:697-731.
    private func HandleDeclsToExportForTest(pkgs: ArrayList<Package>): Unit {
        if (!exportForTest) {
            return
        }
        for (pkg in pkgs) {
            let mangler = BaseMangler()
            let manglerCtx = mangler.PrepareContextForPackage(pkg)
            mangler.CollectLocalDecls(manglerCtx, pkg)
            let isInExtend = ArrayList<Bool>()
            isInExtend.add(false)

            let walker = Walker(pkg, visitPre: { node: Node =>
                if (let Some(extendDecl) <- (node as ExtendDecl)) {
                    if (!extendDecl.TestAttr(Attribute.IMPORTED)) {
                        isInExtend[0] = true
                    }
                }
                if (let Some(decl) <- (node as Decl)) {
                    if (!decl.TestAttr(Attribute.PRIVATE) &&
                        (decl.IsFuncOrProp() || (decl as FuncParam).isSome() || (decl as ExtendDecl).isSome()) &&
                        (isInExtend[0] || IsExternalForeign(decl))) {
                        decl.mangledName = mangler.Mangle(decl)
                    }
                }
                return VisitAction.WALK_CHILDREN
            }, visitPost: { node: Node =>
                if ((node as ExtendDecl).isSome() && !node.TestAttr(Attribute.IMPORTED)) {
                    isInExtend[0] = false
                }
                return VisitAction.KEEP_DECISION
            })
            let _ = walker.Walk()
        }
    }

    public static func IsDeclOpenToMock(decl: Decl): Bool {
        return MockSupportManager.IsDeclOpenToMock(decl)
    }

    public static func IsDeclGeneratedForTest(decl: Decl): Bool {
        return MockUtils.IsMockAccessor(decl) || MockManager.IsMockClass(decl)
    }

    public static func IsMockAccessor(decl: Decl): Bool {
        return MockUtils.IsMockAccessor(decl)
    }

    public static func MarkMockCreationContainingGenericFuncs(pkg: Package): Unit {
        MarkMockCreationContainingGenericFuncsInPackage(pkg)
    }

    public static func MockOnCompilationOption(): String {
        return MOCK_ON_COMPILATION_OPTION
    }

    public static func TestCompilationOption(): String {
        return TEST_COMPILATION_OPTION
    }

    // C++: Sema/Test/TestManager.cpp:87-96.
    public func ReportDoesntSupportMocking(reportOn: Expr, name: String, pkg: String): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_doesnt_support_mocking, reportOn,
            arguments: [name, pkg, MOCK_ON_COMPILATION_OPTION]).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:98-101.
    public func ReportDoesntSupportFrozen(reportOn: Expr): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_frozen_unsupported, reportOn).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:103-106, TestManager::ReportFrozenRequired.
    public func ReportFrozenRequired(reportOn: FuncDecl): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_frozen_required, reportOn,
            arguments: [reportOn.identifier.Val()]).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:118-121.
    public func ReportMockDisabled(reportOn: Expr): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_disabled, reportOn,
            arguments: [MOCK_ON_COMPILATION_OPTION]).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:123-134.
    public func ReportWrongStaticDecl(reportOn: Expr): Unit {
        if (let Some(lambda) <- (reportOn as LambdaExpr)) {
            let body = lambda.funcBody.getOrThrow().body.getOrThrow()
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_mock_wrong_static_decl,
                MakeRange(body.leftCurlPos, lambda.end)).Emit()
            return
        }
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_wrong_static_decl, reportOn).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:236-266.
    public func ExtractMemberAccessFromExpr(expr: Expr): Option<MemberAccess> {
        let callSource = if (let Some(desugared) <- expr.desugarExpr) { desugared } else { expr }
        if (let Some(callExpr) <- (callSource as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                return baseFunc as MemberAccess
            }
            return None
        }
        if (let Some(desugared) <- expr.desugarExpr) {
            if (let Some(block) <- (desugared as Block)) {
                CJC_ASSERT(block.body.size == 2)
                let callExpr = (block.body[1] as CallExpr).getOrThrow()
                return callExpr.baseFunc.getOrThrow() as MemberAccess
            }
        }
        return None
    }

    // C++: Sema/Test/TestManager.cpp:224-233.
    public func WrapWithRequireMockObjectIfNeeded(expr: Expr, target: Decl): Unit {
        if (target.IsStaticOrGlobal()) {
            return
        }
        let memberAccess = ExtractMemberAccessFromExpr(expr)
        CJC_ASSERT(memberAccess.isSome())
        mockManager.getOrThrow().WrapWithRequireMockObject(memberAccess.getOrThrow().baseExpr.getOrThrow())
    }

    // C++: Sema/Test/TestManager.cpp:268-337.
    public func CollectToMockAnnotatedLambdas(lambda: LambdaExpr,
        inLambdaExprs: ArrayList<Expr>): VisitAction {
        if (!lambda.TestAttr(Attribute.MOCK_SUPPORTED) ||
            (mockMode == MockMode.RUNTIME_ERROR && testEnabled)) {
            return VisitAction.WALK_CHILDREN
        }
        if (!testEnabled) {
            ReportNotInTestMode(lambda)
            return VisitAction.WALK_CHILDREN
        } else if (!mockCompatible) {
            ReportMockDisabled(lambda)
            return VisitAction.WALK_CHILDREN
        }
        let lastNode = lambda.funcBody.getOrThrow().body.getOrThrow().GetLastExprOrDecl()
        if (let None <- lastNode) {
            return VisitAction.WALK_CHILDREN
        }
        let lastExpr = lastNode.getOrThrow() as ReturnExpr
        if (let None <- lastExpr) {
            return VisitAction.WALK_CHILDREN
        }
        let expr = DeparenthesizeExpr(lastExpr.getOrThrow().expr.getOrThrow())
        var lastExprTarget: Option<Decl> = None
        if (let Some(assignExpr) <- (expr as AssignExpr)) {
            lastExprTarget = assignExpr.leftValue.getOrThrow().GetTarget()
        } else if (let Some(callExpr) <- (expr as CallExpr)) {
            if (let Some(resolvedFunction) <- callExpr.resolvedFunction) {
                lastExprTarget = Some(resolvedFunction)
            }
        } else {
            lastExprTarget = expr.GetTarget()
        }
        if (let None <- lastExprTarget) {
            return VisitAction.WALK_CHILDREN
        }
        let target = lastExprTarget.getOrThrow()
        let outerPrivate = if (let Some(outer) <- target.outerDecl) {
            outer.TestAttr(Attribute.PRIVATE)
        } else { false }
        if (target.TestAnyAttr(Attribute.PRIVATE, Attribute.CONSTRUCTOR) || IsLocalDecl(target) ||
            target.IsConst() || outerPrivate) {
            ReportWrongStaticDecl(lambda)
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            if (funcDecl.isFrozen) {
                ReportDoesntSupportFrozen(lambda)
                return VisitAction.WALK_CHILDREN
            }
        }
        WrapWithRequireMockObjectIfNeeded(expr, target)
        if (!ShouldHandleMockAnnotatedLambdaValue(target)) {
            return VisitAction.WALK_CHILDREN
        }
        if (!target.TestAttr(Attribute.MOCK_SUPPORTED)) {
            ReportDoesntSupportMocking(expr, target.identifier.Val(), target.fullPackageName)
            return VisitAction.SKIP_CHILDREN
        }
        inLambdaExprs.add(expr)
        return VisitAction.WALK_CHILDREN
    }

    // C++: Sema/Test/TestManager.cpp:108-111.
    public func ReportUnsupportedType(reportOn: Expr): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_unsupported_type, reportOn).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:113-116.
    public func ReportNotInTestMode(reportOn: Expr): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_not_in_test_mode, reportOn,
            arguments: [TEST_COMPILATION_OPTION]).Emit()
    }

    public func PrepareToMock(pkg: Package): Unit {
        if (pkg.files.isEmpty()) {
            return
        }
        // C++: Sema/Test/TestManager.cpp:834-837.
        if (let Some(utils) <- mockUtils) {
            utils.LoadStdDecls()
        }
        if (let Some(manager) <- mockManager) {
            manager.LoadMockLibDecls()
        }
        if (ShouldMarkMockSupported(pkg)) {
            ctx.PrepareManglerContext(pkg)
            // C++: Sema/Test/TestManager.cpp:845.
            mockUtils.getOrThrow().SetGetTypeForTypeParamDecl(pkg)
            CollectInternalDeclUsages(pkg)
            GenerateAccessors(pkg)
            PrepareToSpy(pkg)
            PrepareDecls(pkg)
            ReplaceCallsWithAccessors(pkg)
            ReplaceCallsToForeignFunctions(pkg)
        } else {
            CheckIfNoMockSupportDependencies(pkg)
        }
        HandleEnsurePreparedToMock(pkg)
    }

    // C++: Sema/Test/TestManager.cpp:354-371.
    public func HandleEnsurePreparedToMock(pkg: Package): Unit {
        if (!NeedsMockWalk(pkg, importManager, mockMode == MockMode.ON)) { return }
        let inLambdaExprs = ArrayList<Expr>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!node.IsSamePackage(pkg)) {
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(lambda) <- (node as LambdaExpr)) {
                return CollectToMockAnnotatedLambdas(lambda, inLambdaExprs)
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        for (expr in inLambdaExprs) {
            mockManager.getOrThrow().HandleMockAnnotatedLambdaValue(expr)
        }
    }

    // C++: Sema/Test/TestManager.cpp:429-454.
    public func PrepareDecls(pkg: Package): Unit {
        let decls = DeclsToPrepare()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (let None <- node.curFile) {
                return VisitAction.WALK_CHILDREN
            }
            if (!ShouldPrepareDecl(node, pkg)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(decl) <- (node as Decl)) {
                mockSupportManager.getOrThrow().CollectDeclsToPrepare(decl, decls)
                return VisitAction.SKIP_CHILDREN
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        mockSupportManager.getOrThrow().PrepareDecls(decls)
    }

    // C++: Sema/Test/TestManager.cpp:455-483.
    public func GenerateAccessors(pkg: Package): Unit {
        let decls = ArrayList<Decl>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!node.IsSamePackage(pkg) || (node as ExtendDecl).isSome()) {
                return VisitAction.SKIP_CHILDREN
            }
            let decl = node as Decl
            if (let None <- decl) {
                return VisitAction.WALK_CHILDREN
            }
            if (!MockUtils.CanMock(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            decls.add(decl.getOrThrow())
            return VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
        for (decl in decls) {
            mockSupportManager.getOrThrow().GenerateAccessors(decl)
        }
    }

    // C++: Sema/Test/TestManager.cpp:484-516.
    public func PrepareToSpy(pkg: Package): Unit {
        mockSupportManager.getOrThrow().GenerateSpyCallMarker(pkg)
        let decls = ArrayList<Decl>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!node.IsSamePackage(pkg) || (node as ExtendDecl).isSome()) {
                return VisitAction.SKIP_CHILDREN
            }
            let decl = node as Decl
            if (let None <- decl) {
                return VisitAction.WALK_CHILDREN
            }
            let value = decl.getOrThrow()
            if (!MockUtils.CanMock(value)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(file) <- value.curFile) {
                if (file.curPackage.getOrThrow().fullPackageName == pkg.fullPackageName) {
                    decls.add(value)
                }
            }
            return VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
        for (decl in decls) {
            mockSupportManager.getOrThrow().PrepareToSpy(decl)
        }
    }

    // C++: Sema/Test/TestManager.cpp:517-563.
    public func ReplaceCallsToForeignFunctions(pkg: Package): Unit {
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (let Some(declNode) <- (node as FuncDecl)) {
                if (declNode.TestAttr(Attribute.GENERATED_TO_MOCK)) {
                    return VisitAction.SKIP_CHILDREN
                }
            }
            let refNode = node as RefExpr
            if (let None <- refNode) {
                return VisitAction.WALK_CHILDREN
            }
            let refExpr = refNode.getOrThrow()
            let funcDecl: Option<FuncDecl> = if (let Some(target) <- refExpr.ref.target) {
                target as FuncDecl
            } else { None }
            if (let None <- funcDecl) {
                return VisitAction.SKIP_CHILDREN
            }
            let foreignDecl = funcDecl.getOrThrow()
            if (!IsExternalForeign(foreignDecl)) {
                return VisitAction.SKIP_CHILDREN
            }
            let accessorDecl = mockUtils.getOrThrow().FindMockGlobalDecl(
                foreignDecl, MockUtils.GetForeignAccessorName(foreignDecl))
            if (let None <- accessorDecl) {
                return VisitAction.SKIP_CHILDREN
            }
            let accessorFunc = (accessorDecl.getOrThrow() as FuncDecl)
            CJC_ASSERT(accessorFunc.isSome())
            refExpr.ref = Reference(accessorFunc.getOrThrow().identifier)
            refExpr.ref.target = accessorFunc.getOrThrow()
            if (let Some(callOrPattern) <- refExpr.callOrPattern) {
                if (let Some(callNode) <- (callOrPattern as CallExpr)) {
                    callNode.resolvedFunction = accessorFunc.getOrThrow()
                }
            }
            return VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:564-640.
    public func ReplaceCallsWithAccessors(pkg: Package): Unit {
        let isInConstructor = ArrayList<Bool>([false])
        let isInMockAnnotatedLambda = ArrayList<Bool>([false])
        let outerTy = ArrayList<Option<Ty>>([None])
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (node.astKind == ASTKind.PRIMARY_CTOR_DECL) {
                return VisitAction.SKIP_CHILDREN
            }
            if (IsMockAnnotedLambda(node)) {
                isInMockAnnotatedLambda[0] = true
            }
            if (let Some(extendDecl) <- (node as ExtendDecl)) {
                CJC_ASSERT(outerTy[0].isNone())
                outerTy[0] = extendDecl.extendedType.getOrThrow().GetTy()
            } else if (let Some(inheritableDecl) <- (node as InheritableDecl)) {
                CJC_ASSERT(outerTy[0].isNone())
                outerTy[0] = inheritableDecl.GetTy()
            }
            if (node.curFile.isSome() && !node.IsSamePackage(pkg)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (!MockSupportManager.NeedToSearchCallsToReplaceWithAccessors(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (node.TestAttr(Attribute.CONSTRUCTOR)) {
                isInConstructor[0] = true
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(expr) <- (node as Expr)) {
                let _ = mockSupportManager.getOrThrow().ReplaceExprWithAccessor(expr, isInConstructor[0])
                mockSupportManager.getOrThrow().ReplaceInterfaceDefaultFunc(
                    expr, outerTy[0], isInMockAnnotatedLambda[0])
            }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (node.TestAttr(Attribute.CONSTRUCTOR)) {
                isInConstructor[0] = false
            }
            if (IsMockAnnotedLambda(node)) {
                isInMockAnnotatedLambda[0] = false
            }
            if (let Some(extendDecl) <- (node as ExtendDecl)) {
                CJC_ASSERT(outerTy[0] == extendDecl.extendedType.getOrThrow().GetTy())
                outerTy[0] = None
            } else if (let Some(inheritableDecl) <- (node as InheritableDecl)) {
                CJC_ASSERT(outerTy[0] == inheritableDecl.GetTy())
                outerTy[0] = None
            }
            return VisitAction.KEEP_DECISION
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:733-754.
    private func CollectInternalDeclUsages(pkg: Package): Unit {
        let walker = Walker(pkg, visitPre: { node: Node =>
            var target: Option<Decl> = None
            if (let Some(memberAccess) <- (node as MemberAccess)) {
                target = memberAccess.target
            }
            if (let Some(refExpr) <- (node as RefExpr)) {
                target = refExpr.ref.target
            }
            if (let None <- target) {
                return VisitAction.WALK_CHILDREN
            }
            let targetDecl = target.getOrThrow()
            if (targetDecl.fullPackageName != pkg.fullPackageName) {
                return VisitAction.WALK_CHILDREN
            }
            if (MockUtils.IsMockAccessorRequired(targetDecl) && targetDecl.linkage == Linkage.INTERNAL) {
                mockSupportManager.getOrThrow().WriteUsedInternalDecl(targetDecl)
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:186-207.
    private func CreateMockCall(pkg: Package, call: CallExpr, subst: TypeSubst,
        collect: (Node, TypeSubst) -> Unit): Option<Expr> {
        let typeArgument = typeManager.GetInstantiatedTy(call.baseFunc.getOrThrow().GetTy().getOrThrow().typeArgs[1], subst)
        let mockClass = GenerateMockClassIfNeededAndGet(call, pkg, typeArgument, collect) ?? return None
        let values = ArrayList<Ty>([typeManager.GetInstantiatedTy(call.args[0].GetTy().getOrThrow(), subst)])
        if (MockManager.GetMockKind(call) == MockKind.SPY) { values.add(mockClass.GetTy().getOrThrow()) }
        return MockManager.CreateInitCallOfMockClass(mockClass, call.args, typeManager, typeArgument.typeArgs, values,
            shareArguments: pkg.monoCatalog.isSome())
    }

    // C++: Sema/Test/TestManager.cpp:374-400.
    private func GenerateMockClassIfNeededAndGet(callExpr: CallExpr, pkg: Package, typeArgument: Ty,
        collect: (Node, TypeSubst) -> Unit): Option<ClassDecl> {
        if (!typeArgument.IsClass() && !typeArgument.IsInterface()) {
            ReportUnsupportedType(callExpr)
            return None
        }

        let declToMock = (Ty.GetDeclOfTy(Some(typeArgument)).getOrThrow() as ClassLikeDecl).getOrThrow()
        if (MockSupportManager.DoesClassLikeSupportMocking(declToMock)) {
            let result = mockManager.getOrThrow().GenerateMockClassIfNeededAndGet(
                declToMock, pkg, MockManager.GetMockKind(callExpr))
            if (result.generated) {
                if (let Some(ifaceDecl) <- (declToMock as InterfaceDecl)) {
                    mockSupportManager.getOrThrow().PrepareClassLikeWithDefaults(
                        result.classDecl, ifaceDecl, None)
                }
                collect(result.classDecl, TypeSubst())
            }
            return Some(result.classDecl)
        }

        let packageName = if (let Some(genericDecl) <- declToMock.genericDecl) {
            genericDecl.fullPackageName
        } else {
            declToMock.fullPackageName
        }
        ReportDoesntSupportMocking(callExpr, typeArgument.String(), packageName)
        return None
    }

    public func HandleCreateMock(pkg: Package, collect!: (Node, TypeSubst) -> Unit = { _, _ => }): Unit {
        if (!NeedsMockWalk(pkg, importManager, mockMode == MockMode.ON)) {
            return
        }
        let calls = ArrayList<(CallExpr, TypeSubst)>()
        let empty = TypeSubst()
        let replace = { call: CallExpr, subst: TypeSubst, expr: Expr =>
            if (let Some(catalog) <- pkg.monoCatalog) {
                catalog.mockReplacements[SubstitutionCacheKey(call.objectId, subst, snapshot: true)] = expr
                collect(expr, subst)
            } else { call.desugarExpr = expr }
        }
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!node.IsSamePackage(pkg)) {
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(callExpr) <- (node as CallExpr)) {
                return CollectToCreateMockCalls(callExpr, empty, calls, replace)
            }
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                if (funcDecl.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL) && IsGenericFuncDecl(funcDecl) &&
                    !funcDecl.HasAnno(AstAnnotationKind.FROZEN)) {
                    ReportFrozenRequired(funcDecl)
                }
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        var nextCall = 0
        var nextSite = 0
        while (true) {
            if (let Some(catalog) <- pkg.monoCatalog) {
                while (nextSite < catalog.mockCalls.size) {
                    let (call, subst) = catalog.mockCalls[nextSite]
                    nextSite++
                    if (!catalog.mockReplacements.contains(SubstitutionCacheKey(call.objectId, subst))) {
                        CollectToCreateMockCalls(call, subst, calls, replace)
                    }
                }
            }
            if (nextCall >= calls.size) { break }
            let (call, subst) = calls[nextCall]
            nextCall++
            if (let Some(catalog) <- pkg.monoCatalog &&
                catalog.mockReplacements.contains(SubstitutionCacheKey(call.objectId, subst))) { continue }
            if (let Some(expr) <- CreateMockCall(pkg, call, subst, collect)) { replace(call, subst, expr) }
        }
    }

    private func ShouldMarkMockSupported(pkg: Package): Bool {
        return mockMode == MockMode.ON || (mockCompatibleIfNeeded && IsThereMockUsage(pkg))
    }

    private func IsThereMockUsage(pkg: Package): Bool {
        if (IsThereMockUsageInPackage(pkg, imports: importManager, mockEnabled: mockMode == MockMode.ON)) {
            return true
        }
        for (importedPkg in importManager.GetAllImportedPackages(true)) {
            if (pkg.fullPackageName != importedPkg.srcPackage.fullPackageName &&
                importedPkg.srcPackage.TestAttr(Attribute.MOCK_SUPPORTED)) {
                return true
            }
        }
        return false
    }

    private func MarkNodesMockSupported(pkg: Package): Unit {
        let walker = Walker(pkg, visitPre: { node: Node =>
            MockSupportManager.MarkNodeMockSupportedIfNeeded(node)
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    private func CollectToCreateMockCalls(callExpr: CallExpr, subst: TypeSubst, calls: ArrayList<(CallExpr, TypeSubst)>,
        replace: (CallExpr, TypeSubst, Expr) -> Unit): VisitAction {
        let isMockCall = MockManager.IsMockCall(callExpr)
        if (!isMockCall) {
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(callTy) <- callExpr.GetTy()) {
            if (typeManager.GetInstantiatedTy(callTy, subst).HasGeneric()) {
                replace(callExpr, subst, MockManager.CreateIllegalMockCallException(
                    callExpr.curFile.getOrThrow(), typeManager, importManager))
                return VisitAction.WALK_CHILDREN
            }
        }

        let typeArgument = typeManager.GetInstantiatedTy(callExpr.baseFunc.getOrThrow().GetTy().getOrThrow().typeArgs[1], subst)
        if (!typeArgument.IsClass() && !typeArgument.IsInterface()) {
            ReportUnsupportedType(callExpr)
            return VisitAction.SKIP_CHILDREN
        }

        if (mockCompatible && testEnabled) {
            calls.add((callExpr, subst))
            return VisitAction.WALK_CHILDREN
        } else if (mockMode == MockMode.RUNTIME_ERROR && testEnabled) {
            replace(callExpr, subst, MockManager.CreateIllegalMockCallException(
                callExpr.curFile.getOrThrow(), typeManager, importManager))
        } else if (!testEnabled) {
            ReportNotInTestMode(callExpr)
        } else {
            ReportMockDisabled(callExpr)
        }
        return VisitAction.WALK_CHILDREN
    }

    private func CheckIfNoMockSupportDependencies(pkg: Package): Unit {
        for (importedPkg in importManager.GetAllImportedPackages(true)) {
            if (pkg.fullPackageName != importedPkg.srcPackage.fullPackageName &&
                importedPkg.srcPackage.TestAttr(Attribute.MOCK_SUPPORTED) &&
                !pkg.TestAttr(Attribute.MOCK_SUPPORTED)) {
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.package_mocking_support_inconsistency,
                    BasicDefaultPosition,
                    arguments: [importedPkg.srcPackage.fullPackageName, "--mock=on"]
                ).Emit()
            }
        }
    }

    private func markGeneratedTestDecls(pkg: Package): Unit {
        for (file in pkg.files) {
            for (decl in file.decls) {
                markGeneratedTestDecl(decl)
            }
        }
    }

    private func markGeneratedTestDecl(decl: Decl): Unit {
        if (IsDeclGeneratedForTest(decl)) {
            decl.toBeCompiled = true
        }
        for (member in decl.GetMemberDecls()) {
            markGeneratedTestDecl(member)
        }
    }
}
