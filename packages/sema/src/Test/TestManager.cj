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
    if (let Some(paren) <- (expr as ParenExpr) && let Some(inner) <- paren.expr) {
        return DeparenthesizeExpr(inner)
    }
    return expr
}

public func IsAnyTypeParamUsedInTypeArgs(typeParams: ArrayList<GenericParamDecl>, typeArgs: ArrayList<Type>): Bool {
    for (typeParam in typeParams) {
        let paramTy = typeParam.GetTy() ?? continue
        for (arg in typeArgs) {
            if (let Some(ty) <- arg.GetTy() && ty.Contains(paramTy)) {
                return true
            }
        }
    }
    return false
}

public func IsLocalDecl(decl: Decl): Bool {
    return !decl.TestAttr(Attribute.GLOBAL) && !(decl.outerDecl.map({ d => d.IsNominalDecl() }) ?? false)
}

public func ShouldHandleMockAnnotatedLambdaValue(target: Decl): Bool {
    return target.TestAttr(Attribute.IN_EXTEND) || IsInterfaceDefault(target) || target.IsStaticOrGlobal()
}

func IsInterfaceDefault(target: Decl): Bool {
    return target.TestAttr(Attribute.DEFAULT) &&
        (target.outerDecl.map({ d => d.astKind == ASTKind.INTERFACE_DECL }) ?? false)
}

public func ArePackagesMockSupportConsistent(currentPackage: Package, importedPackage: Package): Bool {
    return !importedPackage.TestAttr(Attribute.MOCK_SUPPORTED) || currentPackage.TestAttr(Attribute.MOCK_SUPPORTED)
}

public func ShouldBeMarkedAsContainingMockCreationCall(callExpr: CallExpr, enclosingFunc: FuncDecl): Bool {
    let resolved = callExpr.resolvedFunction ?? return false
    if (!IsGenericFuncDecl(resolved) ||
        (!MockManager.IsMockCall(callExpr) && !resolved.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL))) {
        return false
    }
    let generic = enclosingFunc.funcBody.flatMap({ body => body.generic }) ?? return false
    let base = callExpr.baseFunc ?? return false
    let ref = (base as NameReferenceExpr) ?? return false
    let args = ref.GetTypeArgumentsOrNone() ?? return false
    return IsAnyTypeParamUsedInTypeArgs(generic.typeParameters, args)
}

// C++: Sema/Test/TestManager.cpp:557-560.
public func IsMockAnnotedLambda(node: Node): Bool {
    return node.astKind == ASTKind.LAMBDA_EXPR && node.TestAttr(Attribute.MOCK_SUPPORTED)
}

// C++: Sema/Test/TestManager.cpp:404-427.
public func ShouldPrepareDecl(node: Node, pkg: Package): Bool {
    let file = node.curFile ?? return false
    if (file.curPackage.getOrThrow() != pkg) {
        let decl = (node as Decl) ?? return false
        let generic = decl.genericDecl ?? return false
        return generic.TestAttr(Attribute.MOCK_SUPPORTED)
    }
    if (let Some(decl) <- (node as Decl) && decl.genericDecl.isSome()) {
        return false
    }
    return MockUtils.CanMock(node)
}

private class GenericMockMarkState {
    var changed = true
    var enclosingGenericFunc: Option<FuncDecl> = None
}

private class AccessorWalkState {
    var isInConstructor = false
    var isInMockAnnotatedLambda = false
    var outerTy: Option<Ty> = None
}

private class ExportWalkState {
    var isInExtend = false
}

private func IsGenericFuncDecl(funcDecl: FuncDecl): Bool {
    return funcDecl.funcBody.flatMap({ body => body.generic }).isSome()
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
    // Marking a callee can make its callers eligible on the next pass.
    let state = GenericMockMarkState()
    while (state.changed) {
        state.changed = false
        state.enclosingGenericFunc = None
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (let Some(fn) <- (node as FuncDecl) && IsGenericFuncDecl(fn)) {
                if (fn.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)) {
                    return VisitAction.SKIP_CHILDREN
                }
                state.enclosingGenericFunc = Some(fn)
            }
            if (let Some(call) <- (node as CallExpr) && let Some(owner) <- state.enclosingGenericFunc &&
                ShouldBeMarkedAsContainingMockCreationCall(call, owner)) {
                owner.EnableAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)
                state.changed = true
            }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (let Some(fn) <- (node as FuncDecl) && IsGenericFuncDecl(fn)) {
                state.enclosingGenericFunc = None
            }
            return VisitAction.KEEP_DECISION
        })
        let _ = walker.Walk()
    }
}

public func IsThereMockUsageInPackage(pkg: Package,
    imports!: Option<SemaImportManager> = None, mockEnabled!: Bool = false): Bool {
    if ((let Some(manager) <- imports) && !NeedsMockWalk(pkg, manager, mockEnabled)) {
        return false
    }
    let walker = Walker(pkg, visitPre: { node: Node =>
        if (let Some(call) <- (node as CallExpr) && call.IsSamePackage(pkg)) {
            let marked = call.resolvedFunction.map({ fn =>
                fn.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)
            }) ?? false
            if (MockManager.IsMockCall(call) || marked) { return VisitAction.STOP_NOW }
        }
        if (node is LambdaExpr && node.IsSamePackage(pkg) && node.TestAttr(Attribute.MOCK_SUPPORTED)) {
            return VisitAction.STOP_NOW
        }
        return VisitAction.WALK_CHILDREN
    })
    return walker.Walk().isStopNow()
}

public class TestManager {
    private let ctx: MockContext = MockContext()
    private let mockUtils: MockUtils
    private let mockManager: Option<MockManager>
    private let mockSupportManager: Option<MockSupportManager>
    private let importManager: SemaImportManager
    private let typeManager: TypeManager
    private let diag: BasicDiagnosticEngine
    private let testEnabled: Bool
    private let mockMode: MockMode
    private let mockCompatibleIfNeeded: Bool
    private let mockCompatible: Bool
    private let exportForTest: Bool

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
        mockUtils = MockUtils(importManager, typeManager, ctx.mangler)
        mockSupportManager = if (mockCompatible) {
            Some(MockSupportManager(typeManager, mockUtils))
        } else { None }
        mockManager = if (mockCompatible && testEnabled) {
            Some(MockManager(importManager, typeManager, mockUtils))
        } else { None }
    }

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
            PreparePackageForTestIfNeeded(pkg)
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
            let state = ExportWalkState()

            let walker = Walker(pkg, visitPre: { node: Node =>
                if (let Some(extendDecl) <- (node as ExtendDecl)) {
                    if (!extendDecl.TestAttr(Attribute.IMPORTED)) {
                        state.isInExtend = true
                    }
                }
                if (let Some(decl) <- (node as Decl)) {
                    if (!decl.TestAttr(Attribute.PRIVATE) &&
                        (decl.IsFuncOrProp() || decl is FuncParam || decl is ExtendDecl) &&
                        (state.isInExtend || IsExternalForeign(decl))) {
                        decl.mangledName = mangler.Mangle(decl)
                    }
                }
                return VisitAction.WALK_CHILDREN
            }, visitPost: { node: Node =>
                if (node is ExtendDecl && !node.TestAttr(Attribute.IMPORTED)) {
                    state.isInExtend = false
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
        if (let Some(lambda) <- (reportOn as LambdaExpr) &&
            let Some(body) <- lambda.funcBody.flatMap({ fn => fn.body })) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_mock_wrong_static_decl,
                MakeRange(body.leftCurlPos, lambda.end)).Emit()
            return
        }
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mock_wrong_static_decl, reportOn).Emit()
    }

    // C++: Sema/Test/TestManager.cpp:236-266.
    public func ExtractMemberAccessFromExpr(expr: Expr): Option<MemberAccess> {
        let source = expr.desugarExpr ?? expr
        let call = match (source) {
            case direct: CallExpr => direct
            case block: Block =>
                if (expr.desugarExpr.isNone()) { return None }
                CJC_ASSERT(block.body.size == 2)
                (block.body[1] as CallExpr) ?? return None
            case _ => return None
        }
        return call.baseFunc.flatMap({ base => base as MemberAccess })
    }

    // C++: Sema/Test/TestManager.cpp:224-233.
    public func WrapWithRequireMockObjectIfNeeded(expr: Expr, target: Decl): Unit {
        if (target.IsStaticOrGlobal()) {
            return
        }
        let receiver = ExtractMemberAccessFromExpr(expr).flatMap({ access => access.baseExpr }) ??
            throw IllegalStateException("expected a receiver for the mock call")
        mockManager.getOrThrow().WrapWithRequireMockObject(receiver)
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
        let body = lambda.funcBody.flatMap({ fn => fn.body }) ?? return VisitAction.WALK_CHILDREN
        let last = body.GetLastExprOrDecl() ?? return VisitAction.WALK_CHILDREN
        let ret = (last as ReturnExpr) ?? return VisitAction.WALK_CHILDREN
        let expr = DeparenthesizeExpr(ret.expr ?? return VisitAction.WALK_CHILDREN)
        let target: Decl = match (expr) {
            case assign: AssignExpr =>
                assign.leftValue.flatMap({ lhs => lhs.GetTarget() }) ?? return VisitAction.WALK_CHILDREN
            case call: CallExpr => call.resolvedFunction ?? return VisitAction.WALK_CHILDREN
            case _ => expr.GetTarget() ?? return VisitAction.WALK_CHILDREN
        }
        let outerPrivate = target.outerDecl.map({ outer => outer.TestAttr(Attribute.PRIVATE) }) ?? false
        if (target.TestAnyAttr(Attribute.PRIVATE, Attribute.CONSTRUCTOR) || IsLocalDecl(target) ||
            target.IsConst() || outerPrivate) {
            ReportWrongStaticDecl(lambda)
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(fn) <- (target as FuncDecl) && fn.isFrozen) {
            ReportDoesntSupportFrozen(lambda)
            return VisitAction.WALK_CHILDREN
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
        mockUtils.LoadStdDecls()
        if (let Some(manager) <- mockManager) {
            manager.LoadMockLibDecls()
        }
        if (ShouldMarkMockSupported(pkg)) {
            ctx.PrepareManglerContext(pkg)
            // C++: Sema/Test/TestManager.cpp:845.
            mockUtils.SetGetTypeForTypeParamDecl(pkg)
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
        if (let Some(manager) <- mockManager) {
            for (expr in inLambdaExprs) {
                manager.HandleMockAnnotatedLambdaValue(expr)
            }
        }
    }

    // C++: Sema/Test/TestManager.cpp:429-454.
    public func PrepareDecls(pkg: Package): Unit {
        let support = mockSupportManager ?? return;
        let decls = DeclsToPrepare()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (let None <- node.curFile) {
                return VisitAction.WALK_CHILDREN
            }
            if (!ShouldPrepareDecl(node, pkg)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(decl) <- (node as Decl)) {
                support.CollectDeclsToPrepare(decl, decls)
                return VisitAction.SKIP_CHILDREN
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        support.PrepareDecls(decls)
    }

    // Collect before generating declarations so the walker never visits its own output.
    private func CollectMockableDecls(pkg: Package): ArrayList<Decl> {
        let decls = ArrayList<Decl>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!node.IsSamePackage(pkg) || node is ExtendDecl) {
                return VisitAction.SKIP_CHILDREN
            }
            let decl = (node as Decl) ?? return VisitAction.WALK_CHILDREN
            if (MockUtils.CanMock(decl)) { decls.add(decl) }
            return VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
        return decls
    }

    // C++: Sema/Test/TestManager.cpp:455-483.
    public func GenerateAccessors(pkg: Package): Unit {
        let support = mockSupportManager ?? return;
        for (decl in CollectMockableDecls(pkg)) {
            support.GenerateAccessors(decl)
        }
    }

    // C++: Sema/Test/TestManager.cpp:484-516.
    public func PrepareToSpy(pkg: Package): Unit {
        let support = mockSupportManager ?? return;
        support.GenerateSpyCallMarker(pkg)
        for (decl in CollectMockableDecls(pkg)) {
            if (let Some(owner) <- decl.curFile.flatMap({ file => file.curPackage }) &&
                owner.fullPackageName == pkg.fullPackageName) {
                support.PrepareToSpy(decl)
            }
        }
    }

    // C++: Sema/Test/TestManager.cpp:517-563.
    public func ReplaceCallsToForeignFunctions(pkg: Package): Unit {
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (node is FuncDecl && node.TestAttr(Attribute.GENERATED_TO_MOCK)) {
                return VisitAction.SKIP_CHILDREN
            }
            let refExpr = (node as RefExpr) ?? return VisitAction.WALK_CHILDREN
            let target = refExpr.ref.target ?? return VisitAction.SKIP_CHILDREN
            let foreignDecl = (target as FuncDecl) ?? return VisitAction.SKIP_CHILDREN
            if (!IsExternalForeign(foreignDecl)) {
                return VisitAction.SKIP_CHILDREN
            }
            let accessor = mockUtils.FindMockGlobalDecl(foreignDecl,
                MockUtils.GetForeignAccessorName(foreignDecl)) ?? return VisitAction.SKIP_CHILDREN
            let fn = (accessor as FuncDecl) ?? throw IllegalStateException("expected a foreign function accessor")
            refExpr.ref = Reference(fn.identifier)
            refExpr.ref.target = fn
            if (let Some(parent) <- refExpr.callOrPattern && let Some(call) <- (parent as CallExpr)) {
                call.resolvedFunction = fn
            }
            return VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:564-640.
    public func ReplaceCallsWithAccessors(pkg: Package): Unit {
        let support = mockSupportManager ?? return;
        let state = AccessorWalkState()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (node.astKind == ASTKind.PRIMARY_CTOR_DECL) {
                return VisitAction.SKIP_CHILDREN
            }
            if (IsMockAnnotedLambda(node)) {
                state.isInMockAnnotatedLambda = true
            }
            if (let Some(extendDecl) <- (node as ExtendDecl)) {
                CJC_ASSERT(state.outerTy.isNone())
                state.outerTy = extendDecl.extendedType.getOrThrow().GetTy()
            } else if (let Some(inheritableDecl) <- (node as InheritableDecl)) {
                CJC_ASSERT(state.outerTy.isNone())
                state.outerTy = inheritableDecl.GetTy()
            }
            if (node.curFile.isSome() && !node.IsSamePackage(pkg)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (!MockSupportManager.NeedToSearchCallsToReplaceWithAccessors(node)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (node.TestAttr(Attribute.CONSTRUCTOR)) {
                state.isInConstructor = true
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(expr) <- (node as Expr)) {
                let _ = support.ReplaceExprWithAccessor(expr, state.isInConstructor)
                support.ReplaceInterfaceDefaultFunc(
                    expr, state.outerTy, state.isInMockAnnotatedLambda)
            }
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            if (node.TestAttr(Attribute.CONSTRUCTOR)) {
                state.isInConstructor = false
            }
            if (IsMockAnnotedLambda(node)) {
                state.isInMockAnnotatedLambda = false
            }
            if (let Some(extendDecl) <- (node as ExtendDecl)) {
                CJC_ASSERT(state.outerTy == extendDecl.extendedType.getOrThrow().GetTy())
                state.outerTy = None
            } else if (let Some(inheritableDecl) <- (node as InheritableDecl)) {
                CJC_ASSERT(state.outerTy == inheritableDecl.GetTy())
                state.outerTy = None
            }
            return VisitAction.KEEP_DECISION
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:733-754.
    private func CollectInternalDeclUsages(pkg: Package): Unit {
        let support = mockSupportManager ?? return;
        let walker = Walker(pkg, visitPre: { node: Node =>
            let targetDecl = match (node) {
                case access: MemberAccess => access.target
                case ref: RefExpr => ref.ref.target
                case _ => None<Decl>
            } ?? return VisitAction.WALK_CHILDREN
            if (targetDecl.fullPackageName != pkg.fullPackageName) {
                return VisitAction.WALK_CHILDREN
            }
            if (MockUtils.IsMockAccessorRequired(targetDecl) && targetDecl.linkage == Linkage.INTERNAL) {
                support.WriteUsedInternalDecl(targetDecl)
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    // C++: Sema/Test/TestManager.cpp:186-207.
    private func CreateMockCall(pkg: Package, call: CallExpr, subst: TypeSubst,
        collect: (Node, TypeSubst) -> Unit): Option<Expr> {
        let typeArgument = typeManager.GetInstantiatedTy(MockTypeOf(call.baseFunc.getOrThrow()).typeArgs[1], subst)
        let mockClass = GenerateMockClassIfNeededAndGet(call, pkg, typeArgument, collect) ?? return None
        let values = ArrayList<Ty>([typeManager.GetInstantiatedTy(MockTypeOf(call.args[0]), subst)])
        if (MockManager.GetMockKind(call) == MockKind.SPY) { values.add(MockTypeOf(mockClass)) }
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

        let declToMock = Ty.GetDeclOfTy(Some(typeArgument)).flatMap({ decl => decl as ClassLikeDecl }) ??
            throw IllegalStateException("missing declaration for " + typeArgument.String())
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

        let packageName = (declToMock.genericDecl ?? declToMock).fullPackageName
        ReportDoesntSupportMocking(callExpr, typeArgument.String(), packageName)
        return None
    }

    public func HandleCreateMock(pkg: Package, collect!: (Node, TypeSubst) -> Unit = { _, _ => }): Unit {
        if (!NeedsMockWalk(pkg, importManager, mockMode == MockMode.ON)) {
            return
        }
        let calls = ArrayQueue<(CallExpr, TypeSubst)>()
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
        // Collection can append sites. Drain each batch before processing the next
        // pending call so that a replacement is never generated twice.
        var nextSite = 0
        while (true) {
            if (let Some(catalog) <- pkg.monoCatalog && nextSite < catalog.mockCalls.size) {
                let end = catalog.mockCalls.size
                for (index in nextSite..end) {
                    let (call, subst) = catalog.mockCalls[index]
                    if (!catalog.mockReplacements.contains(SubstitutionCacheKey(call.objectId, subst))) {
                        CollectToCreateMockCalls(call, subst, calls, replace)
                    }
                }
                nextSite = end
                continue
            }
            let (call, subst) = calls.remove() ?? break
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

    private func CollectToCreateMockCalls(callExpr: CallExpr, subst: TypeSubst, calls: ArrayQueue<(CallExpr, TypeSubst)>,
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

        let typeArgument = typeManager.GetInstantiatedTy(MockTypeOf(callExpr.baseFunc.getOrThrow()).typeArgs[1], subst)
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
