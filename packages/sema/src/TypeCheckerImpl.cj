package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.SemaImportManager
import cjcj::option.GetHardwareConcurrency
import cjcj::utils.{CJC_ASSERT, ProfileRecorder, TaskQueue, TaskResult}

private let CORES_REQUIRED_WARMUP: UInt64 = 8u64

private let emptyInstDupExtraArgs: Array<Int64> = []

private struct InstDupMemoKey <: Hashable & Equatable<InstDupMemoKey> {
    let declId: Int64
    let checkExtend: Bool
    let argCount: Int64
    let arg0: Int64
    let arg1: Int64
    let extraArgs: Array<Int64>
    let cachedHash: Int64

    @OverflowWrapping
    init(declId: Int64, checkExtend: Bool, typeArgs: ArrayList<Ty>) {
        this.declId = declId
        this.checkExtend = checkExtend
        let n = typeArgs.size
        this.argCount = n
        let a0 = if (n > 0) { typeArgs[0].objectId } else { 0 }
        let a1 = if (n > 1) { typeArgs[1].objectId } else { 0 }
        this.arg0 = a0
        this.arg1 = a1
        let extras = if (n > 2) { Array<Int64>(n - 2, { i => typeArgs[i + 2].objectId }) } else { emptyInstDupExtraArgs }
        this.extraArgs = extras
        var h = declId * 1315423911 + (if (checkExtend) { 17 } else { 31 }) + n * 1000003
        h = (h * 1315423911) ^ a0
        h = (h * 1315423911) ^ a1
        for (id in extras) {
            h = (h * 1315423911) ^ id
        }
        this.cachedHash = h
    }

    public func hashCode(): Int64 { cachedHash }

    public operator func ==(right: InstDupMemoKey): Bool {
        if (cachedHash != right.cachedHash || declId != right.declId || checkExtend != right.checkExtend ||
            argCount != right.argCount || arg0 != right.arg0 || arg1 != right.arg1) {
            return false
        }
        for (i in 0..extraArgs.size) {
            if (extraArgs[i] != right.extraArgs[i]) { return false }
        }
        return true
    }

    public operator func !=(right: InstDupMemoKey): Bool { !(this == right) }
}

// C++ src/Sema/PreCheck.cpp:60-69 MarkInvalidInheritanceForNonClassLike.
public func MarkInvalidInheritanceForNonClassLike(decl: InheritableDecl): Unit {
    CJC_ASSERT(!decl.IsClassLikeDecl())
    for (inheritedType in decl.inheritedTypes) {
        if ((let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) &&
            !inheritedDecl.IsClassLikeDecl()) {
            decl.EnableAttr(Attribute.IN_REFERENCE_CYCLE)
        }
    }
}

public enum SynPos {
    | NONE
    | EXPR_ARG
    | IMPLICIT_RETURN
    | LEFT_VALUE
    | UNUSED
}

public enum MatchResult {
    | NONE
    | UNIQUE
    | AMBIGUOUS
}

// C++ src/Sema/TypeCheckerImpl.h:102-104.
public enum LambdaSource {
    | USER
    | SPAWN
    | TRY_HANDLE
}

private func SynPosIndex(value: SynPos): Int64 {
    return match (value) {
        case SynPos.NONE => 0
        case SynPos.EXPR_ARG => 1
        case SynPos.IMPLICIT_RETURN => 2
        case SynPos.LEFT_VALUE => 3
        case SynPos.UNUSED => 4
    }
}

extend SynPos <: Equatable<SynPos> {
    public operator func ==(right: SynPos): Bool {
        return SynPosIndex(this) == SynPosIndex(right)
    }

    public operator func !=(right: SynPos): Bool {
        return !(this == right)
    }
}

public class CheckerContext {
    private var astContext: ASTContext
    private var synthesizePos: SynPos

    public init(ctx: ASTContext, synthesizePos: SynPos) {
        astContext = ctx
        this.synthesizePos = synthesizePos
    }

    public func Ctx(): ASTContext {
        return astContext
    }

    public func SynthPos(): SynPos {
        return synthesizePos
    }

    public func With(newPos: SynPos): CheckerContext {
        return CheckerContext(astContext, newPos)
    }
}

public class CollectDeclsInfo {
    public let funcDecls: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let initFuncDecls: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let nonFuncDecls: ArrayList<Decl> = ArrayList<Decl>()
    public let staticFuncDecls: ArrayList<Decl> = ArrayList<Decl>()
    public let annotations: ArrayList<ArrayLit> = ArrayList<ArrayLit>()

    public init() {}
}

public class TypeCheckerImpl {
    // C++ TypeCheckerImpl.h:1773: cache lifetime is the checker lifetime.
    internal let inoutCache = HashMap<FuncDecl, Bool>()
    // Constructors whose cycles may run through helpers; checked once all package bodies are resolved.
    internal let pendingConstructorCalls = ArrayList<FuncBody>()
    public var typeManager: TypeManager
    public var ci: Option<CompilerInstance> = None
    public var diag: Option<BasicDiagnosticEngine> = None
    public var importManager: Option<SemaImportManager> = None
    public let scopeManager: ScopeManager = ScopeManager()
    public let mainFunctionMap: HashMap<Node, ArrayList<Decl>> = HashMap<Node, ArrayList<Decl>>()

    public init(ci!: Option<CompilerInstance> = None, typeManager!: TypeManager = TypeManager(),
        diag!: Option<BasicDiagnosticEngine> = None,
        importManager!: Option<SemaImportManager> = None) {
        this.ci = ci
        this.typeManager = typeManager
        this.diag = diag
        this.importManager = importManager
    }

    public func FilterSumUpperbound(ma: MemberAccess, typeVar: GenericsTy, decl: Decl): Bool {
        let constraint = typeManager.constraints.GetOrCreate(typeVar)
        let sum = constraint.sum
        var idx: Int64 = 0
        while (idx < sum.values.size) {
            let sumTy = sum.values[idx]
            var hasMemberOfTargetSignature = false
            if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
                for ((foundDecl, upperBounds) in upperBoundEntries) {
                    var containsUpperBound = false
                    for (upperBound in upperBounds) {
                        if (upperBound == sumTy) {
                            containsUpperBound = true
                            break
                        }
                    }
                    if (containsUpperBound && typeManager.IsTyEqual(decl.GetTy().getOrThrow(),
                        foundDecl.GetTy().getOrThrow())) {
                        hasMemberOfTargetSignature = true
                        break
                    }
                }
            }
            if (!hasMemberOfTargetSignature) {
                let _ = sum.Remove(sumTy)
            } else {
                idx++
            }
        }
        if (sum.values.size == 1 && !sum.values[0].IsAny()) {
            let equalTy = sum.values[0]
            if (constraint.eq.values.isEmpty()) {
                let _ = constraint.eq.Add(equalTy)
            }
            if (!typeManager.IsTyEqual(typeVar, equalTy)) {
                return false
            }
        }
        return true
    }

    public func PickConstaintFromTys(tv: GenericsTy, tys: TySet, isUB: Bool): MatchResult {
        var result = MatchResult.NONE
        try (cs = typeManager.constraints.CommitScope()) {
            var cnt: Int64 = 0
            var target: Option<Ty> = None
            for (ty in tys.values) {
                if (if (isUB) { typeManager.IsSubtype(tv, ty) } else { typeManager.IsSubtype(ty, tv) }) {
                    cnt++
                    target = Some(ty)
                }
                typeManager.constraints.Reset()
            }
            if (cnt > 1) {
                result = MatchResult.AMBIGUOUS
            } else if (cnt == 1) {
                if (let Some(targetTy) <- target) {
                    let _ = if (isUB) {
                        typeManager.IsSubtype(tv, targetTy)
                    } else {
                        typeManager.IsSubtype(targetTy, tv)
                    }
                }
                result = MatchResult.UNIQUE
            } else {
                result = MatchResult.NONE
            }
        }
        return result
    }

    public func PickConstaintFromTys(tv1: Ty, tv2: Ty, tys: ArrayList<(Ty, Ty)>, isUB: Bool): MatchResult {
        var result = MatchResult.NONE
        try (cs = typeManager.constraints.CommitScope()) {
            var cnt: Int64 = 0
            var target1: Option<Ty> = None
            var target2: Option<Ty> = None
            for (tysEntry in tys) {
                let ty1 = tysEntry[0]
                let ty2 = tysEntry[1]
                if (if (isUB) {
                    typeManager.IsSubtype(tv1, ty1) && typeManager.IsSubtype(tv2, ty2)
                } else {
                    typeManager.IsSubtype(ty1, tv1) && typeManager.IsSubtype(ty2, tv2)
                }) {
                    cnt++
                    target1 = Some(ty1)
                    target2 = Some(ty2)
                }
                typeManager.constraints.Reset()
            }
            if (cnt > 1) {
                result = MatchResult.AMBIGUOUS
            } else if (cnt == 1) {
                if ((let Some(targetTy1) <- target1) && (let Some(targetTy2) <- target2)) {
                    let _ = if (isUB) {
                        typeManager.IsSubtype(tv1, targetTy1) && typeManager.IsSubtype(tv2, targetTy2)
                    } else {
                        typeManager.IsSubtype(targetTy1, tv1) && typeManager.IsSubtype(targetTy2, tv2)
                    }
                }
                result = MatchResult.UNIQUE
            } else {
                result = MatchResult.NONE
            }
        }
        return result
    }

    public func WarmupCache(ctx: ASTContext): Unit {
        try (recorder = ProfileRecorder("PrepareTypeCheck", "WarmupCache")) {
            let numProcessors = GetHardwareConcurrency()
            if (numProcessors < CORES_REQUIRED_WARMUP) {
                return
            }
            let scopeNames = ctx.searcher.GetScopeNamesByPrefix(ctx, TOPLEVEL_SCOPE_NAME)
            let numScopeNames = UInt64(scopeNames.size)
            if (numProcessors < numScopeNames) {
                return
            }
            let cache = HashMap<String, ArrayList<Symbol>>()
            let taskQueue = TaskQueue(Int64(scopeNames.size))
            let results = ArrayList<TaskResult<Unit>>()
            let searchers = ArrayList<Searcher>()
            for (_ in 0..scopeNames.size) {
                searchers.add(Searcher())
            }
            var idx: Int64 = 0
            while (idx < scopeNames.size) {
                let scopeName = scopeNames[idx]
                let searcher = searchers[idx]
                results.add(taskQueue.AddTask<Unit>({ =>
                    let query = CompoundQuery(QueryKind.NOT)
                    let scopeAndDecl = CompoundQuery(QueryKind.AND)
                    scopeAndDecl.children.add(ScopeQuery(scopeName))
                    let declOrFuncParam = CompoundQuery(QueryKind.OR)
                    declOrFuncParam.children.add(ASTKindQuery("decl", matchKind: MatchKind.SUFFIX))
                    declOrFuncParam.children.add(ASTKindQuery("func_param"))
                    scopeAndDecl.children.add(declOrFuncParam)
                    query.children.add(scopeAndDecl)
                    query.children.add(ASTKindQuery("extend_decl"))
                    let _ = searcher.Search(ctx, query)
                }))
                idx++
            }
            taskQueue.RunAndWaitForAllTasksCompleted()
            var firstFailure: Option<Exception> = None
            for (result in results) {
                try {
                    result.get()
                } catch (e: Exception) {
                    if (firstFailure.isNone()) { firstFailure = Some(e) }
                }
            }
            if (let Some(e) <- firstFailure) { throw e }
            for (searcher in searchers) {
                for ((key, value) in searcher.GetCache()) {
                    cache[key] = value
                }
            }
            ctx.searcher.SetCache(cache)
        }
    }

    public func GetToplevelDecls(ctx: ASTContext): ArrayList<Symbol> {
        let query = CompoundQuery(QueryKind.AND)
        query.children.add(ScopeLevelQuery(0u32))
        query.children.add(ASTKindQuery("decl", matchKind: MatchKind.SUFFIX))
        return ctx.searcher.Search(ctx, query, order: SearchOrder.POS_ASC)
    }

    public func GetAllDecls(ctx: ASTContext): ArrayList<Symbol> {
        return ctx.searcher.Search(ctx, ASTKindQuery("decl", matchKind: MatchKind.SUFFIX),
            order: SearchOrder.POS_ASC)
    }

    public func GetGenericCandidates(ctx: ASTContext): ArrayList<Symbol> {
        return ctx.searcher.Search(ctx,
            "ast_kind : class_decl || ast_kind : interface_decl || ast_kind : struct_decl || ast_kind : enum_decl || " +
            "ast_kind : func_decl || ast_kind : extend_decl || ast_kind : builtin_decl", order: SearchOrder.POS_ASC)
    }

    public func GetAllStructDecls(ctx: ASTContext): ArrayList<Symbol> {
        return ctx.searcher.Search(ctx,
            "ast_kind : class_decl || ast_kind : interface_decl || ast_kind : struct_decl || ast_kind : enum_decl || " +
            "ast_kind : extend_decl", order: SearchOrder.POS_ASC)
    }

    // C++ src/Sema/PreCheck.cpp:1323-1330 TypeCheckerImpl::CheckDupInterfaceInStructDecl.
    public func CheckDupInterfaceInStructDecl(decl: InheritableDecl): Unit {
        if (!Ty.IsTyCorrect(decl.GetTy())) {
            return
        }
        CheckInstDupSuperInterfaces(decl, decl, TypeSubst(), checkExtend: false)
    }

    // C++ src/Sema/PreCheck.cpp:1334-1347 TypeCheckerImpl::CheckInheritanceCycleHelper.
    public func CheckInheritanceCycleHelper<T>(ctx: ASTContext, decl: Decl, typeNode: Type,
        path: ArrayList<Decl>, extendDecl!: Option<ExtendDecl> = None): Unit where T <: Decl {
        if (typeNode.astKind == ASTKind.REF_TYPE || typeNode.astKind == ASTKind.QUALIFIED_TYPE) {
            if ((let Some(target) <- typeNode.GetTarget()) &&
                (let Some(typeAliasDecl) <- (target as TypeAliasDecl)) &&
                (let Some(aliasedType) <- typeAliasDecl.typeNode)) {
                if (typeAliasDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) { return }
                CheckInheritanceCycleHelper<T>(ctx, decl, aliasedType, path, extendDecl: extendDecl)
            } else if (let Some(target) <- typeNode.GetTarget()) {
                match (target.checkFlag) {
                    case InheritanceVisitStatus.VISITED => ()
                    case _ => CheckInheritanceCycleDFS(ctx, target, path, extendDecl: extendDecl)
                }
            }
        } else {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_inheritance_non_ref_type, decl, arguments: [decl.identifier.Val()]).Emit()
        }
    }

    // C++ src/Sema/PreCheck.cpp:1350-1364 TypeCheckerImpl::CheckInheritanceCycleWithExtend.
    public func CheckInheritanceCycleWithExtend(ctx: ASTContext, decl: InheritableDecl,
        path: ArrayList<Decl>): Unit {
        let extends = typeManager.GetDeclExtends(decl)
        for (extendDecl in extends) {
            for (inheritedType in extendDecl.inheritedTypes) {
                inheritedType.SetTy(GetTyFromASTType(ctx, inheritedType))
                let target = Ty.GetDeclPtrOfTy(inheritedType.GetTy())
                if ((let Some(targetDecl) <- target) &&
                    (let Some(interfaceDecl) <- (targetDecl as InterfaceDecl))) {
                    match (interfaceDecl.checkFlag) {
                        case InheritanceVisitStatus.VISITED => ()
                        case _ => CheckInheritanceCycleDFS(ctx, interfaceDecl, path,
                            extendDecl: Some(extendDecl))
                    }
                } else {
                    CheckInheritanceCycleHelper<InterfaceDecl>(ctx, decl, inheritedType, path,
                        extendDecl: Some(extendDecl))
                }
            }
        }
    }

    // C++ src/Sema/PreCheck.cpp:1367-1391 TypeCheckerImpl::CheckInheritanceCycleDFS.
    public func CheckInheritanceCycleDFS(ctx: ASTContext, decl: Decl, path: ArrayList<Decl>,
        extendDecl!: Option<ExtendDecl> = None): Unit {
        match (decl.checkFlag) {
            case InheritanceVisitStatus.VISITING =>
                CheckInheritanceCycleDFSHandleVisiting(decl, path, extendDecl)
                return
            case _ => ()
        }

        decl.checkFlag = InheritanceVisitStatus.VISITING
        path.add(decl)

        if (let Some(classLikeDecl) <- (decl as ClassLikeDecl)) {
            for (inheritedType in classLikeDecl.inheritedTypes) {
                let target = Ty.GetDeclPtrOfTy(inheritedType.GetTy())
                if ((let Some(targetDecl) <- target) && targetDecl.IsNominalDecl()) {
                    match (targetDecl.checkFlag) {
                        case InheritanceVisitStatus.VISITED => ()
                        case _ => CheckInheritanceCycleDFS(ctx, targetDecl, path, extendDecl: extendDecl)
                    }
                } else {
                    CheckInheritanceCycleHelper<ClassLikeDecl>(ctx, decl, inheritedType, path,
                        extendDecl: extendDecl)
                }
            }
            CheckInheritanceCycleWithExtend(ctx, classLikeDecl, path)
        }

        path.remove(at: path.size - 1)
        decl.checkFlag = InheritanceVisitStatus.VISITED
    }

    // C++ src/Sema/PreCheck.cpp:1394-1400 TypeCheckerImpl::CheckInheritanceCycleDFSHandleVisiting.
    public func CheckInheritanceCycleDFSHandleVisiting(decl: Decl, path: ArrayList<Decl>,
        extendDecl: Option<ExtendDecl>): Unit {
        let diagInfo = ConstructDiagInfoForCycle(decl, path)
        let diagnoseNode: Decl = if (let Some(value) <- extendDecl) { value } else { decl }
        DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_inheritance_cycle, diagnoseNode, arguments: [diagInfo]).Emit()
    }

    public func GetDupInterfaceRecursively(triggerNode: Node, interfaceTy: Ty, instantiateMap: TypeSubst,
        res: ArrayList<InterfaceTy>, passedClassLikeDecls: ArrayList<ClassLikeDecl>): Option<Decl> {
        let insTy = typeManager.GetInstantiatedTy(interfaceTy, instantiateMap)
        if (!Ty.IsTyCorrect(insTy) || !insTy.IsInterface()) {
            return None
        }
        let ity = (insTy as InterfaceTy).getOrThrow()
        for (value in res) {
            if (refEq(value, ity)) {
                if (let Some(interfaceDecl) <- ity.declPtr) {
                    return Some(interfaceDecl)
                }
                return None
            }
        }
        res.add(ity)
        let interfaceDecl = ity.declPtr.getOrThrow()
        let superInstantiateMap = GenerateTypeMapping(interfaceDecl, ity.typeArgs)
        if (superInstantiateMap.IsEmpty()) {
            return None
        }
        return GetDupSuperInterface(triggerNode, interfaceDecl, superInstantiateMap, passedClassLikeDecls)
    }

    public func GetExtendDupSuperInterface(triggerNode: Node, decl: InheritableDecl, instantiateMap: TypeSubst,
        res: ArrayList<InterfaceTy>, passedClassLikeDecls: ArrayList<ClassLikeDecl>): Option<Decl> {
        if (!decl.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(decl.GetTy())) {
            return None
        }
        let extends = typeManager.GetDeclExtends(decl)
        if (extends.isEmpty()) { return None }
        let actual = typeManager.GetInstantiatedTy(decl.GetTy().getOrThrow(), instantiateMap)
        if (!Ty.IsTyCorrect(actual)) { return None }
        let args = actual.typeArgs
        var collected = false
        for (extendDecl in extends) {
            if (extendDecl.GetGeneric().isNone() || extendDecl.inheritedTypes.isEmpty()) { continue }
            if ((let Some(file) <- triggerNode.curFile) && (let Some(manager) <- importManager) &&
                !manager.IsExtendAccessible(file, extendDecl, None)) { continue }
            if (!typeManager.CheckGenericDeclInstantiation(Some(extendDecl), args)) { continue }
            // Ordinary interface diamonds are legal. Compare only extensions against the full hierarchy.
            if (!collected) {
                for (base in typeManager.GetAllSuperTys(actual, withExtended: false).values) {
                    if ((let Some(iface) <- (base as InterfaceTy)) && !refEq(actual, base)) { res.add(iface) }
                }
                collected = true
            }
            let extendInstMap = GenerateTypeMapping(extendDecl, args)
            for (interfaceType in extendDecl.inheritedTypes) {
                if (!Ty.IsTyCorrect(interfaceType.GetTy())) {
                    continue
                }
                let ret = GetDupInterfaceRecursively(triggerNode, interfaceType.GetTy().getOrThrow(), extendInstMap,
                    res, passedClassLikeDecls)
                if (let Some(value) <- ret) {
                    return Some(value)
                }
            }
        }
        return None
    }

    public func GetDupSuperInterface(triggerNode: Node, decl: InheritableDecl, instantiateMap: TypeSubst,
        passedClassLikeDecls: ArrayList<ClassLikeDecl>, checkExtend!: Bool = true): Option<Decl> {
        if (decl.IsClassLikeDecl()) {
            let classLikeDecl = (decl as ClassLikeDecl).getOrThrow()
            for (passedDecl in passedClassLikeDecls) {
                if (refEq(passedDecl, classLikeDecl)) {
                    return None
                }
            }
            passedClassLikeDecls.add(classLikeDecl)
        }
        let instInterfaceTys = ArrayList<InterfaceTy>()
        for (interfaceType in decl.inheritedTypes) {
            if (!Ty.IsTyCorrect(interfaceType.GetTy())) {
                continue
            }
            let ret = GetDupInterfaceRecursively(triggerNode, interfaceType.GetTy().getOrThrow(), instantiateMap,
                instInterfaceTys, passedClassLikeDecls)
            if (let Some(value) <- ret) {
                return Some(value)
            }
        }
        if (checkExtend) {
            return GetExtendDupSuperInterface(triggerNode, decl, instantiateMap, instInterfaceTys,
                passedClassLikeDecls)
        }
        return None
    }

    private func EmitDupSuperInterfaceDiag(triggerNode: Node, decl: InheritableDecl,
        interfaceDecl: Option<Decl>): Unit {
        if (let Some(value) <- interfaceDecl) {
            let baseDecl = Ty.GetDeclPtrOfTy(decl.GetTy())
            let name = if (let Some(base) <- baseDecl) { base.identifier.Val() } else { Ty.ToString(decl.GetTy()) }
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_inherit_duplicate_interface, triggerNode, triggerNode.begin, arguments: [DeclKindToString(decl), name,
                    value.identifier.Val()]).Emit()
        }
    }

    // C++ src/Sema/TypeChecker.cpp:2639-2651 TypeCheckerImpl::CheckInstDupSuperInterfaces.
    public func CheckInstDupSuperInterfaces(triggerNode: Node, decl: InheritableDecl, instantiateMap: TypeSubst,
        checkExtend!: Bool = true): Unit {
        let (owner, duplicate) = FindInstDuplicate(triggerNode, decl, instantiateMap, checkExtend)
        EmitDupSuperInterfaceDiag(triggerNode, owner, duplicate)
    }

    private func FindInstDuplicate(trigger: Node, decl: InheritableDecl, subst: TypeSubst,
        checkExtend: Bool): (InheritableDecl, Option<Decl>) {
        var owner = decl
        var mapping = subst
        let seen = HashSet<Int64>()
        while (seen.add(owner.objectId)) {
            let duplicate = GetDupSuperInterface(trigger, owner, mapping, ArrayList<ClassLikeDecl>(),
                checkExtend: checkExtend)
            if (duplicate.isSome() || mapping.IsEmpty()) { return (owner, duplicate) }
            let ty = owner.GetTy().flatMap({ t => t as ClassTy }) ?? break
            let parent = ty.GetSuperClassTy() ?? break
            if (!parent.HasGeneric()) { break }
            let actual = typeManager.GetInstantiatedTy(parent, mapping)
            if (!Ty.IsTyCorrect(actual)) { break }
            owner = parent.decl ?? break
            mapping = GenerateTypeMapping(owner, actual.typeArgs)
        }
        return (decl, None)
    }

    private func CheckInstDupSuperInterfacesMemoized(triggerNode: Node, target: Decl, typeArgs: ArrayList<Ty>,
        checkExtend: Bool, memo: HashMap<InstDupMemoKey, (Bool, InheritableDecl, Option<Decl>)>): VisitAction {
        let key = InstDupMemoKey(target.objectId, checkExtend, typeArgs)
        let inheritable = (target as InheritableDecl).getOrThrow()
        if (let Some((mappingEmpty, owner, dupDecl)) <- memo.get(key)) {
            if (mappingEmpty) { return VisitAction.SKIP_CHILDREN }
            EmitDupSuperInterfaceDiag(triggerNode, owner, dupDecl)
            return VisitAction.WALK_CHILDREN
        }
        let typeMapping = GenerateTypeMapping(target, typeArgs)
        if (typeMapping.IsEmpty()) {
            memo[key] = (true, inheritable, None)
            return VisitAction.SKIP_CHILDREN
        }
        let (owner, dupDecl) = FindInstDuplicate(triggerNode, inheritable, typeMapping, checkExtend)
        memo[key] = (false, owner, dupDecl)
        EmitDupSuperInterfaceDiag(triggerNode, owner, dupDecl)
        return VisitAction.WALK_CHILDREN
    }

    // C++ src/Sema/TypeChecker.cpp:2653-2670 TypeCheckerImpl::CheckInstDupSuperInterfaces(Type).
    public func CheckInstDupSuperInterfaces(typeNode: Type): VisitAction {
        if (!Ty.IsTyCorrect(typeNode.GetTy())) {
            return VisitAction.SKIP_CHILDREN
        }
        let typeTarget = GetRealTarget(typeNode.GetTarget())
        if ((let None <- typeTarget) || !typeTarget.getOrThrow().IsNominalDecl()) {
            return VisitAction.WALK_CHILDREN
        }
        let target = typeTarget.getOrThrow()
        let typeMapping = GenerateTypeMapping(target, typeNode.GetTy().getOrThrow().typeArgs)
        if (typeMapping.IsEmpty()) {
            return VisitAction.SKIP_CHILDREN
        }
        CheckInstDupSuperInterfaces(typeNode, (target as InheritableDecl).getOrThrow(), typeMapping,
            checkExtend: !typeNode.GetTy().getOrThrow().HasGeneric())
        return VisitAction.WALK_CHILDREN
    }

    // C++ src/Sema/TypeChecker.cpp:2672-2692 TypeCheckerImpl::CheckInstDupSuperInterfaces(Expr).
    public func CheckInstDupSuperInterfaces(expr: Expr): VisitAction {
        if (!Ty.IsTyCorrect(expr.GetTy())) {
            return VisitAction.WALK_CHILDREN
        }
        var target = GetRealTarget(expr.GetTarget())
        let instTys = GetInstantiationTypesOrNone(expr) ?? return VisitAction.WALK_CHILDREN
        if ((let None <- target) || instTys.isEmpty()) {
            return VisitAction.WALK_CHILDREN
        }
        if (IsClassOrEnumConstructor(target.getOrThrow())) {
            target = target.getOrThrow().outerDecl
        }
        if ((let None <- target) || !target.getOrThrow().IsNominalDecl()) {
            return VisitAction.WALK_CHILDREN
        }
        let nominalTarget = target.getOrThrow()
        let instantiateMap = GenerateTypeMapping(nominalTarget, instTys)
        if (instantiateMap.IsEmpty()) {
            return VisitAction.SKIP_CHILDREN
        }
        CheckInstDupSuperInterfaces(expr, (nominalTarget as InheritableDecl).getOrThrow(), instantiateMap)
        return VisitAction.WALK_CHILDREN
    }

    // C++ src/Sema/TypeChecker.cpp:2694-2722 TypeCheckerImpl::CheckInstDupSuperInterfacesEntry.
    public func CheckInstDupSuperInterfacesEntry(node: Node): Unit {
        let memo = HashMap<InstDupMemoKey, (Bool, InheritableDecl, Option<Decl>)>()
        let visitor = { current: Node =>
            match (current.astKind) {
                case ASTKind.REF_TYPE | ASTKind.QUALIFIED_TYPE =>
                    let typeNode = (current as Type).getOrThrow()
                    if (!Ty.IsTyCorrect(typeNode.GetTy())) {
                        return VisitAction.SKIP_CHILDREN
                    }
                    let typeTarget = GetRealTarget(typeNode.GetTarget())
                    if ((let None <- typeTarget) || !typeTarget.getOrThrow().IsNominalDecl()) {
                        return VisitAction.WALK_CHILDREN
                    }
                    return CheckInstDupSuperInterfacesMemoized(
                        typeNode, typeTarget.getOrThrow(), typeNode.GetTy().getOrThrow().typeArgs,
                        !typeNode.GetTy().getOrThrow().HasGeneric(), memo)
                case ASTKind.REF_EXPR | ASTKind.MEMBER_ACCESS =>
                    let expr = (current as Expr).getOrThrow()
                    if (!Ty.IsTyCorrect(expr.GetTy())) {
                        return VisitAction.WALK_CHILDREN
                    }
                    let instTys = GetInstantiationTypesOrNone(expr) ?? return VisitAction.WALK_CHILDREN
                    if (instTys.isEmpty()) { return VisitAction.WALK_CHILDREN }
                    var target = GetRealTarget(expr.GetTarget())
                    if (target.isNone()) { return VisitAction.WALK_CHILDREN }
                    if (IsClassOrEnumConstructor(target.getOrThrow())) {
                        target = target.getOrThrow().outerDecl
                    }
                    if ((let None <- target) || !target.getOrThrow().IsNominalDecl()) {
                        return VisitAction.WALK_CHILDREN
                    }
                    return CheckInstDupSuperInterfacesMemoized(
                        expr, target.getOrThrow(), instTys, true, memo)
                case _ => return VisitAction.WALK_CHILDREN
            }
        }
        if (let Some(pkg) <- (node as Package)) {
            for (file in pkg.files) {
                memo.clear() // Private extension visibility is file-specific.
                Walker(file, visitPre: visitor).Walk()
            }
        } else {
            Walker(node, localVisits: typeManager.IsBodyWorker(), visitPre: visitor).Walk()
        }
    }

    public func GetSymsByASTKind(ctx: ASTContext, astKind: ASTKind,
        order!: SearchOrder = SearchOrder.POS_DESC): ArrayList<Symbol> {
        return ctx.searcher.Search(ctx, ASTKindQuery(astKind), order: order)
    }

    public func Lookup(ctx: ASTContext, name: String, scopeName: String, node: Node,
        isSetter!: Bool = false): ArrayList<Decl> {
        return Lookup(typeManager, ctx, name, scopeName, node, isSetter: isSetter, importManager: importManager)
    }

    public func LookupTopLevel(ctx: ASTContext, name: String, scopeName: String, node: Node,
        isSetter!: Bool = false): ArrayList<Decl> {
        return LookupTopLevel(typeManager, ctx, name, scopeName, node, isSetter: isSetter, importManager: importManager)
    }

    public func FieldLookup(ctx: ASTContext, decl: Option<Decl>, fieldName: String,
        info!: LookupInfo = LookupInfo()): ArrayList<Decl> {
        let _ = ctx
        return FieldLookup(typeManager, decl, fieldName, info: info, importManager: importManager)
    }

    public func ExtendFieldLookup(ctx: ASTContext, file: File, ty: Option<Ty>, fieldName: String): ArrayList<Decl> {
        let _ = ctx
        return ExtendFieldLookup(typeManager, file, ty, fieldName, importManager: importManager)
    }

    public func SynReferenceSeparately(ctx: ASTContext, scopeName: String, expr: Expr,
        hasLocalDecl: Bool): Candidate {
        let candidate = Candidate()
        if (let Some(ty) <- expr.GetTy()) {
            if (Ty.IsTyCorrect(ty)) {
                candidate.tys.add(ty)
                candidate.hasDecl = false
                return candidate
            }
        }
        if (let Some(refExpr) <- (expr as RefExpr)) {
            let lookupScope = if (hasLocalDecl) { scopeName } else { GetParentScopeName(scopeName) }
            let decls = Lookup(ctx, refExpr.ref.identifier.Val(), lookupScope, refExpr)
            for (decl in decls) {
                candidate.decls.add(decl)
            }
            candidate.hasDecl = !candidate.decls.isEmpty()
        } else if (let Some(memberAccess) <- (expr as MemberAccess)) {
            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                if (let Some(baseTy) <- baseExpr.GetTy()) {
                    let decls = FieldLookup(ctx, Ty.GetDeclPtrOfTy(baseTy), memberAccess.field.Val(),
                        info: LookupInfo(baseTy: baseTy, file: memberAccess.curFile))
                    for (decl in decls) {
                        candidate.decls.add(decl)
                    }
                    candidate.hasDecl = !candidate.decls.isEmpty()
                }
            }
        }
        return candidate
    }

    public func RemoveTargetNotMeetExtendConstraint(baseTy: Option<Ty>, targets: ArrayList<Decl>): Unit {
        TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(typeManager, baseTy, targets)
    }

    public func RemoveTargetNotMeetExtendConstraint(baseTy: Ty, targets: ArrayList<Decl>): Unit {
        TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(typeManager, Some(baseTy), targets)
    }

    public func GetTyFromASTType(ctx: ASTContext, node: Option<Node>): Ty {
        return GetTyFromASTNode(typeManager, ctx, node, importManager: importManager, diag: diag)
    }

    public func GetTyFromASTType(ctx: ASTContext, node: Node): Ty {
        return GetTyFromASTNode(typeManager, ctx, node, importManager: importManager, diag: diag)
    }

    public func GetTyFromASTDecl(decl: Decl, typeArgs: ArrayList<Ty>): Ty {
        return GetTyFromASTDecl(typeManager, decl, typeArgs)
    }

    public func SetDeclTy(decl: Decl): Unit {
        SetDeclTy(typeManager, decl)
    }

    public func SetTypeAliasDeclTy(ctx: ASTContext, tad: TypeAliasDecl): Unit {
        SetTypeAliasDeclTy(typeManager, ctx, tad)
    }

    public func ResolveOneDecl(ctx: ASTContext, decl: Decl): Unit {
        ResolveOneDecl(typeManager, ctx, decl, importManager: importManager, diag: diag)
    }

    public func ResolveDecls(ctx: ASTContext): Unit {
        ResolveDecls(typeManager, ctx, importManager: importManager, diag: diag)
    }

    public func ResolveTypeAlias(ctx: ASTContext): Unit {
        ResolveTypeAlias(typeManager, ctx, importManager: importManager, diag: diag)
    }

    public func SetTypeTy(ctx: ASTContext, typeNode: Type): Unit {
        SetTypeTy(typeManager, ctx, typeNode, importManager: importManager, diag: diag)
    }

    public func SubstituteTypeAliasForAlias(tad: TypeAliasDecl): Unit {
        SubstituteTypeAliasForAlias(typeManager, tad)
    }

    public func ResolveNames(ctx: ASTContext): Unit {
        ResolveNames(typeManager, ctx, importManager: importManager, diag: diag)
    }

    public func PreSetDeclType(ctx: ASTContext): Unit {
        PreSetDeclType(typeManager, ctx, importManager: importManager, diag: diag)
    }
}
