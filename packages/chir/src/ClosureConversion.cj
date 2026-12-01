package cjcj::chir

import std.collection.*
import std.core.Box as CoreBox
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{GlobalOptions, OptimizationFlag, OptimizationLevel}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, StaticCast}
import cjcj::utils.ProfileRecorder

private let GENERIC_VIRTUAL_FUNC: String = "$GenericVirtualFunc"
private let INST_VIRTUAL_FUNC: String = "$InstVirtualFunc"
private let CC_FUNC_IMPL_PREFIX: String = "$Cf"
private let CC_LAMBDA_IMPL_PREFIX: String = "$Cl"
private let CC_CAPTURED_PREFIX: String = "$Captured_"
private let CC_FUNC_PREFIX: String = "_CC"
private let MANGLE_CANGJIE_PREFIX: String = "_C"
private let GENERIC_THIS_SRC_NAME: String = "This"

// C++: CHIR/Transformation/ClosureConversion.cpp:29-58.
private func IsArkInteropLambdaSignature(srcFunc: Function): Bool {
    let originalType = srcFunc.GetOriginalLambdaType()
    if (originalType.isNone()) {
        return false
    }
    let funcType = originalType.getOrThrow()
    let paramTypes = funcType.GetParamTypes()
    if (paramTypes.size != 2) {
        return false
    }
    let getTypeName = { rawTy: Option<Type> =>
        if (rawTy.isNone()) {
            return ""
        }
        var ty = rawTy.getOrThrow()
        if (let Some(refTy) <- (ty as RefType)) {
            ty = refTy.GetRootBaseType()
        }
        if (let Some(customTy) <- (ty as CustomType)) {
            return customTy.GetCustomTypeDef().GetSrcCodeIdentifier()
        }
        return ""
    }
    return getTypeName(Some(paramTypes[0])) == "JSContext" &&
        getTypeName(Some(paramTypes[1])) == "JSCallInfo" &&
        getTypeName(Some(funcType.GetReturnType())) == "JSValue"
}

// C++: CHIR/Transformation/ClosureConversion.cpp:306-311.
private func PrintMutableVarInfo(pos: Position): Unit {
    let posMsg = " in the line:" + pos.line.toString() + " and the column:" + pos.column.toString()
    let message = "The mut var" + posMsg + " was boxed"
    println(message)
}

// C++: CHIR/Transformation/ClosureConversion.cpp:313-318.
private func PrintNestedFuncInfo(pos: Position): Unit {
    let posMsg = " in the line:" + pos.line.toString() + " and the column:" + pos.column.toString()
    let message = "The nested func" + posMsg + " was closure converted"
    println(message)
}

// C++: CHIR/Transformation/ClosureConversion.cpp:554-559.
private func PrintGlobalFuncInfo(pos: Position): Unit {
    let posMsg = " in the line:" + pos.line.toString() + " and the column:" + pos.column.toString()
    let message = "The top level func" + posMsg + " was closure converted"
    println(message)
}

// C++: CHIR/Transformation/ClosureConversion.cpp:411-431.
private func GenerateSrcCodeIdentifier(memberVar: Value): String {
    var memberName = memberVar.GetSrcCodeIdentifier()
    if (memberName.isEmpty()) {
        if (let Some(envLocalVar) <- memberVar.AsLocalVar()) {
            if (let Some(expr) <- envLocalVar.GetExpr()) {
                if (let Some(loadEnvVar) <- (expr as Load)) {
                    memberName = loadEnvVar.GetLocation().GetSrcCodeIdentifier()
                }
            }
        }
    }
    if (memberName.isEmpty()) {
        memberName = memberVar.GetIdentifier()
    }
    return memberName
}

// C++: CHIR/Transformation/ClosureConversion.cpp:171-190.
private func IsCFuncOrInCFunc(srcFunc: Lambda): Bool {
    let srcFuncTy = srcFunc.GetFuncType() ??
        throw IllegalStateException("ClosureConversion lambda has no function type")
    if (srcFuncTy.IsCFunc()) {
        return true
    }
    var blockGroup = srcFunc.GetParentBlockGroup() ??
        throw IllegalStateException("ClosureConversion lambda has no parent block group")
    while (blockGroup.GetOwnerFunc().isNone()) {
        let ownedExpr = blockGroup.GetOwnerExpression() ??
            throw IllegalStateException("ClosureConversion block group has no owner")
        if (let Some(lambda) <- (ownedExpr as Lambda)) {
            let lambdaTy = lambda.GetFuncType() ??
                throw IllegalStateException("ClosureConversion enclosing lambda has no function type")
            if (lambdaTy.IsCFunc()) {
                return true
            }
            blockGroup = lambda.GetParentBlockGroup() ??
                throw IllegalStateException("ClosureConversion enclosing lambda has no parent block group")
        } else {
            blockGroup = ownedExpr.GetParentBlockGroup() ??
                throw IllegalStateException("ClosureConversion owner expression has no parent block group")
        }
    }
    return false
}

private func LiftCustomDefType(def: CustomTypeDef, converter: TypeConverterForCC): Unit {
    let preVisit = { expr: Expression =>
        converter.VisitExpr(expr)
        return VisitResult.CONTINUE
    }
    for (method in def.GetMethods()) {
        Visitor.Visit(method, preVisit)
        converter.VisitValue(method)
    }
    converter.VisitDef(def)
}

private func LambdaIsUnused(lambda: Lambda): Bool {
    let lambdaResult = lambda.GetResult().getOrThrow()
    let users = lambdaResult.GetUsers()
    let lambdaBody = lambda.GetBody().getOrThrow()
    var isUnused = true
    for (user in users) {
        if (user.IsDebug()) {
            continue
        }
        var currentGroup = user.GetParentBlockGroup()
        var isInLambdaBody = false
        while (currentGroup.isSome()) {
            let actualGroup = currentGroup.getOrThrow()
            if (actualGroup == lambdaBody) {
                isInLambdaBody = true
                break
            }
            if (let Some(ownerExpr) <- actualGroup.GetOwnerExpression()) {
                currentGroup = ownerExpr.GetParentBlockGroup()
            } else {
                break
            }
        }
        if (!isInLambdaBody) {
            isUnused = false
            break
        }
    }
    return isUnused
}

private func GetNonDebugUsers(value: Value): ArrayList<Expression> {
    let nonDebugUsers = ArrayList<Expression>()
    for (user in value.GetUsers()) {
        if (!user.IsDebug()) {
            nonDebugUsers.add(user)
        }
    }
    return nonDebugUsers
}

private func CheckLambdaUsingForMultiThread(lambda: Lambda): Bool {
    let returnTy = lambda.GetReturnType()
    if (returnTy.isNone()) {
        return false
    }
    let returnNoRef = returnTy.getOrThrow().StripAllRefs()
    if (!returnNoRef.IsClass()) {
        return false
    }
    let classTy = returnNoRef as ClassType
    if (classTy.isNone()) {
        return false
    }
    let classDef = classTy.getOrThrow().GetClassDef()
    return classDef.GetPackageName() == "std.core" && classDef.GetSrcCodeIdentifier() == "Future"
}

private class LambdaInline {
    private let opts: GlobalOptions
    private let inlinePass: FunctionInline

    public init(builder: CHIRBuilder, opts: GlobalOptions) {
        this.opts = opts
        inlinePass = FunctionInline(builder, OptimizationLevel.O2, opts.chirDebugOptimizer)
    }

    public func InlineLambda(funcs: ArrayList<Lambda>): Unit {
        if (!opts.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            return
        }
        for (lambdaFunc in funcs) {
            if (lambdaFunc.GetFuncType().getOrThrow().IsCFunc()) {
                continue
            }
            RunOnLambda(lambdaFunc)
        }
    }

    private func RunOnLambda(lambda: Lambda): Unit {
        let lambdaResult = lambda.GetResult().getOrThrow()
        if (LambdaIsUnused(lambda) && !opts.enableCompileDebug) {
            for (user in lambdaResult.GetUsers()) {
                user.RemoveSelfFromBlock()
            }
            lambda.RemoveSelfFromBlock()
            PrintOptInfo(lambda, opts.chirDebugOptimizer, "EraseUselessLambdas")
            return
        }
        let users = lambdaResult.GetUsers()
        if (users.size != 1 || !users[0].IsApply()) {
            return
        }
        let apply = (users[0] as Apply).getOrThrow()
        if (apply.GetCallee() == lambdaResult) {
            inlinePass.DoFunctionInline(apply, "functionInlineForLambda")
            if (!opts.enableCompileDebug) {
                lambda.RemoveSelfFromBlock()
            }
            return
        }
        if (IsLambdaPassToEasyFunc(lambda)) {
            inlinePass.DoFunctionInline(apply, "functionInlineForLambda")
            let newUsers = lambdaResult.GetUsers()
            if (newUsers[0].IsApply() && (newUsers[0] as Apply).getOrThrow().GetCallee() == lambdaResult) {
                inlinePass.DoFunctionInline((newUsers[0] as Apply).getOrThrow(), "functionInlineForLambda")
            }
            if (!opts.enableCompileDebug) {
                lambda.RemoveSelfFromBlock()
            }
        }
    }

    private func IsLambdaPassToEasyFunc(lambda: Lambda): Bool {
        if (CheckLambdaUsingForMultiThread(lambda)) {
            return false
        }
        let lambdaResult = lambda.GetResult().getOrThrow()
        let users = lambdaResult.GetUsers()
        CJC_ASSERT(users.size == 1 && users[0].IsApply())
        let apply = (users[0] as Apply).getOrThrow()
        var index = apply.GetArgs().size
        let args = apply.GetArgs()
        var i: Int64 = 0
        while (i < args.size) {
            if (args[i] == lambdaResult) {
                index = i
                break
            }
            i++
        }
        if (index == args.size || !apply.GetCallee().IsFuncWithBody()) {
            return false
        }
        let callee = apply.GetCallee().AsFunction().getOrThrow()
        CJC_ASSERT(index < callee.GetParams().size)
        let lambdaArg = callee.GetParams()[index]
        let lambdaArgUsers = GetNonDebugUsers(lambdaArg)
        if (lambdaArgUsers.size != 1) {
            return false
        }
        let onlyUser = lambdaArgUsers[0]
        if (!onlyUser.IsApply()) {
            return false
        }
        let onlyApply = (onlyUser as Apply).getOrThrow()
        return onlyApply.GetCallee() == lambdaArg
    }
}

public class ClosureConversion {
    private let builder: CHIRBuilder
    private let opts: GlobalOptions
    private var pkg: Option<Package> = None
    private let genericAutoEnvBaseDefs: HashMap<String, ClassDef> = HashMap<String, ClassDef>()
    private let instAutoEnvBaseDefs: HashMap<String, ClassDef> = HashMap<String, ClassDef>()
    private var frozenWrappers: Option<HashMap<String, ClassDef>> = None
    private let instAutoEnvWrapperDefs: HashMap<String, ClassDef> = HashMap<String, ClassDef>()
    private let autoEnvImplDefs: HashMap<String, ClassDef> = HashMap<String, ClassDef>()
    private let boxClassMap: HashMap<Type, ClassDef> = HashMap<Type, ClassDef>()
    private let convertedCache: HashMap<Int64, Function> = HashMap<Int64, Function>()
    private let duplicateLambdaName: HashMap<String, Int64> = HashMap<String, Int64>()
    // C++: CHIR/Transformation/ClosureConversion.h:147.
    private let ccOutFuncsRawMangle: HashSet<String> = HashSet<String>()
    private let typeConvertMap: HashMap<Type, Type> = HashMap<Type, Type>()
    private let needConvertedGenericTys: HashSet<Type> = HashSet<Type>()
    private let srcCodeImportedFuncs: ArrayList<Function> = ArrayList<Function>()
    private let uselessClasses: ArrayList<ClassDef> = ArrayList<ClassDef>()
    private let uselessLambda: ArrayList<Function> = ArrayList<Function>()

    public init(builder: CHIRBuilder, opts!: GlobalOptions = GlobalOptions(),
        srcCodeImportedFuncs!: ArrayList<Function> = ArrayList<Function>()) {
        this.builder = builder
        this.opts = opts
        for (fn in srcCodeImportedFuncs) {
            this.srcCodeImportedFuncs.add(fn)
        }
    }

    public func GetUselessClassDef(): ArrayList<ClassDef> {
        return uselessClasses.clone()
    }

    public func GetUselessLambda(): ArrayList<Function> {
        return uselessLambda.clone()
    }

    // C++: CHIR/Transformation/ClosureConversion.cpp:931-934.
    public func GetCCOutFuncsRawMangle(): HashSet<String> {
        let result = HashSet<String>()
        for (rawMangledName in ccOutFuncsRawMangle) {
            result.add(rawMangledName)
        }
        return result
    }

    public func RunOnPackage(pkg: Package): Unit {
        this.pkg = pkg
        ConvertGlobalFunctions(pkg)
        InlineLambda(CollectNestedFunctions(pkg))
        let nestedFuncs = CollectNestedFunctions(pkg)
        ConvertNestedFunctions(nestedFuncs)
        ConvertExpressions(pkg)
        LiftType(pkg)
        ModifyTypeMismatchInVTable()
        ModifyTypeMismatchInExpr()
        CreateVTableForAutoEnvDef()
    }

    private func InlineLambda(funcs: ArrayList<Lambda>): Unit {
        LambdaInline(builder, opts).InlineLambda(funcs)
    }

    private func CurrentPackage(): Package {
        return pkg ?? throw IllegalStateException("ClosureConversion package is not initialized")
    }

    private func CollectNestedFunctions(pkg: Package): ArrayList<Lambda> {
        let nestedFuncs = ArrayList<Lambda>()
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            let oldNestedFuncNum = nestedFuncs.size
            if (let Some(body) <- fn.GetBody()) {
                CollectNestedFunctionsInBlockGroup(body, nestedFuncs)
            }
            // C++: CHIR/Transformation/ClosureConversion.cpp:956-961.
            if (opts.enIncrementalCompilation && nestedFuncs.size != oldNestedFuncNum &&
                !fn.GetRawMangledName().isEmpty()) {
                ccOutFuncsRawMangle.add(fn.GetRawMangledName())
            }
        }
        return nestedFuncs
    }

    private func CollectNestedFunctionsInBlockGroup(group: BlockGroup, nestedFuncs: ArrayList<Lambda>): Unit {
        CollectNestedLambdasNoCopy(group, nestedFuncs)
    }

    private func CreateVTableForAutoEnvDef(): Unit {
        try (recorder = ProfileRecorder("ClosureConversion", "CreateVTableForAutoEnvDef")) {
            let defs = ArrayList<CustomTypeDef>()
            for ((_, genericDef) in genericAutoEnvBaseDefs) {
                defs.add(genericDef)
            }
            for ((_, instDef) in instAutoEnvBaseDefs) {
                defs.add(instDef)
            }
            for ((_, wrapperDef) in instAutoEnvWrapperDefs) {
                defs.add(wrapperDef)
            }
            for ((_, implDef) in autoEnvImplDefs) {
                defs.add(implDef)
            }
            let generator = GenerateVTable(CurrentPackage(), defs, builder, opts, "CreateVTableForAutoEnvDef")
            generator.CreateVTable()
            generator.SetSrcFuncType()
        }
    }

    private func ConvertNestedFunctions(funcs: ArrayList<Lambda>): Unit {
        for (lambdaFunc in funcs) {
            RecordDuplicateLambdaName(lambdaFunc)
            let funcTy = lambdaFunc.GetFuncType() ??
                throw IllegalStateException("ClosureConversion lambda has no function type")
            if (funcTy.IsCFunc()) {
                LiftNestedFunctionWithCFuncType(lambdaFunc)
                continue
            }
            let rawEnvs = lambdaFunc.GetCapturedVariables()
            let boxedEnvs = BoxAllMutableVars(rawEnvs)
            let autoEnvBaseDef = GetOrCreateAutoEnvBaseDef(funcTy)
            let autoEnvImplDef = GetOrCreateAutoEnvImplDef(lambdaFunc, autoEnvBaseDef, boxedEnvs)
            let result = lambdaFunc.GetResult() ??
                throw IllegalStateException("ClosureConversion lambda has no result")
            let users = result.GetUsers()
            for (user in users) {
                if (user.GetParentBlock().isSome()) {
                    ReplaceUserPoint(lambdaFunc, user, boxedEnvs, autoEnvImplDef)
                }
            }
            // C++: CHIR/Transformation/ClosureConversion.cpp:1313-1315.
            if (opts.chirDebugOptimizer) {
                PrintNestedFuncInfo(lambdaFunc.GetDebugLocation().GetBeginPos())
            }
            RemoveGetInstantiateValue(users)
            lambdaFunc.DetachLiftedBodyAndRemoveSelf()
        }

        DoFunctionInlineForLambda()
    }

    private func LambdaCanBeInlined(user: Expression, lambda: Function): Bool {
        if (user.GetExprKind() != ExprKind.APPLY) {
            return false
        }
        let callee = (user as Apply).getOrThrow().GetCallee()
        if (lambda != callee) {
            return false
        }

        let isRecursive = CoreBox<Bool>(false)
        let preVisit: VisitExprActionFunc = { expr =>
            if (expr.GetExprKind() == ExprKind.APPLY &&
                (expr as Apply).getOrThrow().GetCallee() == callee) {
                isRecursive.value = true
                return VisitResult.STOP
            } else if (expr.GetExprKind() == ExprKind.TRY_APPLY &&
                (expr as TryApply).getOrThrow().GetCallee() == callee) {
                isRecursive.value = true
                return VisitResult.STOP
            }
            return VisitResult.CONTINUE
        }
        Visitor.Visit(callee.AsFunction().getOrThrow(), preVisit)
        return !isRecursive.value
    }

    private func DoFunctionInlineForLambda(): Unit {
        if (!opts.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            return
        }
        let funcInline = FunctionInline(builder, OptimizationLevel.O2, opts.chirDebugOptimizer)
        for ((_, autoEnvImplDef) in autoEnvImplDefs) {
            for (lambda in autoEnvImplDef.GetMethods()) {
                if (lambda.GetSrcCodeIdentifier() == GENERIC_VIRTUAL_FUNC) {
                    continue
                }
                for (user in lambda.GetUsers()) {
                    if (LambdaCanBeInlined(user, lambda)) {
                        funcInline.DoFunctionInline((user as Apply).getOrThrow(), "functionInlineForLambda")
                    }
                }
            }
        }
    }

    private func ConvertGlobalFunctions(pkg: Package): Unit {
        let funcs = pkg.GetGlobalFunctions(includePureAbstract: true)
        for (fn in funcs) {
            if (IsClosureConversionGeneratedFunction(fn)) {
                continue
            }
            if (fn.IsCFFIWrapper()) {
                continue
            }
            let funcTy = fn.GetFuncType() ?? continue
            if (funcTy.IsCFunc()) {
                continue
            }
            let users = fn.GetUsers()
            var convertFlag = false
            for (user in users) {
                if (IsCalleeOfApply(user, fn)) {
                    continue
                }
                if (user.GetParentBlock().isNone()) {
                    continue
                }
                let autoEnvBaseDef = GetOrCreateAutoEnvBaseDef(funcTy)
                let autoEnvImplDef = GetOrCreateAutoEnvImplDef(fn, autoEnvBaseDef)
                ReplaceUserPoint(fn, user, autoEnvImplDef)
                convertFlag = true
                // C++: CHIR/Transformation/ClosureConversion.cpp:2206-2208.
                if (opts.chirDebugOptimizer) {
                    PrintGlobalFuncInfo(fn.GetDebugLocation().GetBeginPos())
                }
            }
            // C++: CHIR/Transformation/ClosureConversion.cpp:2209-2214.
            if (opts.enIncrementalCompilation && convertFlag && !fn.GetRawMangledName().isEmpty()) {
                ccOutFuncsRawMangle.add(fn.GetRawMangledName())
            }
            RemoveGetInstantiateValue(users)
        }
    }

    private func LiftType(pkg: Package): Unit {
        let convertTypeToClosure: ConvertTypeFunc = { ty: Type => ConvertTypeToClosureType(ty) }
        func convertTypeToInstBase(ty: Type): Type {
            // Official LiftType (ClosureConversion.cpp:1531-1543 @63bf237b): the AutoEnv def is keyed by the
            // modal-free function type and the function type's modal is re-applied to the instantiated base.
            let funcType = StaticCast<FuncType>(ty)
            let dataFuncType = StaticCast<FuncType>(builder.WithModal(funcType, ModalInfo()))
            let autoEnvBaseDef = GetOrCreateAutoEnvBaseDef(dataFuncType)
            let nestedConverter = TypeConverterForCC(convertTypeToClosure, convertTypeToInstBase, builder)
            LiftCustomDefType(autoEnvBaseDef, nestedConverter)
            let convertedFuncType = ConvertFuncArgsAndRetType(dataFuncType)
            let autoEnvTy = builder.WithModal(InstantiateAutoEnvBaseType(autoEnvBaseDef, convertedFuncType),
                funcType.GetModalInfo())
            return builder.context.GetRefTy(autoEnvTy)
        }
        let converter = TypeConverterForCC(convertTypeToClosure, convertTypeToInstBase, builder)
        let funcs = pkg.GetGlobalFunctions(includePureAbstract: true)
        let bodies = CollectExpressions(funcs, { expr =>
            // These instructions only lift their result, and a primitive type lifts to itself.
            if ((expr is BinaryExpression || expr is UnaryExpression || expr is Constant) &&
                (let Some(ty) <- expr.GetResultType()) && ty.IsPrimitive()) {
                if (let Some(constant) <- (expr as Constant)) {
                    return !constant.GetValue().GetType().getOrThrow().IsPrimitive()
                }
                return false
            }
            true
        }, skipMarked: false)
        for (i in 0..funcs.size) {
            // The converter can intern AutoEnv definitions and rewrite shared literals.
            for (expr in bodies[i]) { converter.VisitExpr(expr) }
            converter.VisitValue(funcs[i])
        }
        for (globalVar in pkg.GetGlobalVars()) {
            converter.VisitValue(globalVar)
        }
        for (def in pkg.GetAllCustomTypeDef()) {
            if (def.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            converter.VisitDef(def)
        }
        LiftGenericTypes()
        for (ty in builder.GetAllCustomTypes()) {
            StaticCast<CustomType>(ty).ResetAllInstantiatedType()
        }
    }

    private func PassJobs(): Int64 {
        return if (opts.chirDebugOptimizer) { 1 } else { Int64(opts.GetJobs()) }
    }

    private func CollectExpressions(funcs: ArrayList<Function>, include: (Expression) -> Bool,
        skipMarked!: Bool = true): ArrayList<ArrayList<Expression>> {
        return MapPassInputs<Function, ArrayList<Expression>>(funcs, PassJobs(), { fn =>
            let selected = ArrayList<Expression>()
            if (fn.GetBody().isSome() && !(skipMarked && fn.TestAttr(Attribute.SKIP_ANALYSIS))) {
                CollectExpressionsFromGroup(fn.GetBody().getOrThrow(), selected, include)
            }
            selected
        })
    }

    private func CollectExpressionsFromGroup(group: BlockGroup, result: ArrayList<Expression>,
        include: (Expression) -> Bool): Unit {
        for (block in group.GetBlocksRef()) {
            for (expr in block.GetExpressionsRef()) {
                if (include(expr)) { result.add(expr) }
                for (idx in 0..expr.GetNumOfBlockGroups()) {
                    CollectExpressionsFromGroup(expr.GetBlockGroup(idx), result, include)
                }
            }
        }
    }

    private func ConvertExpressions(pkg: Package): Unit {
        let funcs = pkg.GetGlobalFuncsWithBody()
        let batches = CollectExpressions(funcs, { expr =>
            if (let Some(apply) <- (expr as Apply)) { ApplyNeedConvertToInvoke(apply) }
            else if (let Some(call) <- (expr as TryApply)) { TryApplyNeedConvertToTryInvoke(call) }
            else { TypeCastNeedConvertToBox(expr) || TypeCastNeedConvertToUnBox(expr) ||
                BoxNeedConvertToTypeCast(expr) || UnBoxNeedConvertToTypeCast(expr) }
        })
        let parents = HashMap<Int64, ClassType>()
        let byOwner = HashMap<Int64, ArrayList<Expression>>()
        let active = ArrayList<Function>()
        for (i in 0..funcs.size) {
            if (batches[i].isEmpty()) { continue }
            active.add(funcs[i])
            byOwner[funcs[i].nodeId] = batches[i]
            // Define AutoEnv classes in source order before workers update calls.
            for (expr in batches[i]) {
                if (let Some(call) <- (expr as Apply)) {
                    parents[expr.nodeId] = ResolveAutoEnvCallParentType(call.GetCallee(), expr)
                } else if (let Some(call) <- (expr as TryApply)) {
                    parents[expr.nodeId] = ResolveAutoEnvCallParentType(call.GetCallee(), expr)
                }
            }
        }
        ParallelForFuncs<Unit>(active, builder, PassJobs(), { fn, local =>
            ConvertExpressionsInFunction(byOwner[fn.nodeId], parents, local)
        }, orderGlobalUsers: true)
    }

    private func ConvertExpressionsInFunction(exprs: ArrayList<Expression>, parents: HashMap<Int64, ClassType>,
        local: CHIRBuilder): Unit {
        for (expr in exprs) {
            if (let Some(call) <- (expr as Apply)) {
                ConvertApplyToInvoke(call, parents[expr.nodeId], local)
                continue
            }
            if (let Some(call) <- (expr as TryApply)) {
                ConvertTryApplyToTryInvoke(call, parents[expr.nodeId], local)
                continue
            }
            if (TypeCastNeedConvertToBox(expr)) {
                let cast = (expr as TypeCast) ??
                    throw IllegalStateException("ClosureConversion TypeCast branch is not a TypeCast")
                let resultTy = cast.GetResultType() ??
                    throw IllegalStateException("ClosureConversion TypeCast has no result type")
                let parent = cast.GetParentBlock() ??
                    throw IllegalStateException("ClosureConversion TypeCast has no parent block")
                let box = local.CreateBox(resultTy, cast.GetSourceValue(), parent)
                cast.ReplaceWith(box)
                continue
            }
            if (TypeCastNeedConvertToUnBox(expr)) {
                let cast = (expr as TypeCast) ??
                    throw IllegalStateException("ClosureConversion TypeCast branch is not a TypeCast")
                let resultTy = cast.GetResultType() ??
                    throw IllegalStateException("ClosureConversion TypeCast has no result type")
                let parent = cast.GetParentBlock() ??
                    throw IllegalStateException("ClosureConversion TypeCast has no parent block")
                let unbox = local.CreateUnBoxToValue(resultTy, cast.GetSourceValue(), parent)
                cast.ReplaceWith(unbox)
                continue
            }
            if (BoxNeedConvertToTypeCast(expr)) {
                let box = (expr as Box) ??
                    throw IllegalStateException("ClosureConversion Box branch is not a Box")
                let resultTy = box.GetResultType() ??
                    throw IllegalStateException("ClosureConversion Box has no result type")
                let parent = box.GetParentBlock() ??
                    throw IllegalStateException("ClosureConversion Box has no parent block")
                let typecast = local.CreateClassStaticCast(resultTy, box.GetSourceValue(), parent)
                box.ReplaceWith(typecast)
                continue
            }
            if (UnBoxNeedConvertToTypeCast(expr)) {
                let unbox = (expr as UnBoxToValue) ??
                    throw IllegalStateException("ClosureConversion UnBoxToValue branch is not an UnBoxToValue")
                let resultTy = unbox.GetResultType() ??
                    throw IllegalStateException("ClosureConversion UnBoxToValue has no result type")
                let parent = unbox.GetParentBlock() ??
                    throw IllegalStateException("ClosureConversion UnBoxToValue has no parent block")
                let typecast = local.CreateClassStaticCast(resultTy, unbox.GetSourceValue(), parent)
                unbox.ReplaceWith(typecast)
                continue
            }
        }
    }

    private func ConvertCompositionalType(ty: Type): Type {
        if (let Some(tupleTy) <- (ty as TupleType)) {
            return builder.context.GetTupleTy(ConvertTypeArgs(tupleTy.GetTypeArgs()), modal: ty.GetModalInfo())
        } else if (let Some(funcTy) <- (ty as FuncType)) {
            return ConvertFuncType(funcTy)
        } else if (let Some(enumTy) <- (ty as EnumType)) {
            return builder.context.GetEnumTy(enumTy.GetEnumDef(), ConvertTypeArgs(enumTy.GetGenericArgs()),
                modal: ty.GetModalInfo())
        } else if (let Some(structTy) <- (ty as StructType)) {
            return builder.context.GetStructTy(structTy.GetStructDef(), ConvertTypeArgs(structTy.GetGenericArgs()),
                modal: ty.GetModalInfo())
        } else if (let Some(classTy) <- (ty as ClassType)) {
            return builder.context.GetClassTy(classTy.GetClassDef(), ConvertTypeArgs(classTy.GetGenericArgs()),
                modal: ty.GetModalInfo())
        } else if (let Some(rawArrayTy) <- (ty as RawArrayType)) {
            return builder.context.GetRawArrayTy(ConvertTypeToClosureType(rawArrayTy.GetElementType()),
                dims: rawArrayTy.GetDims(), modal: ty.GetModalInfo())
        } else if (let Some(varrayTy) <- (ty as VArrayType)) {
            return builder.context.GetVArrayTy(ConvertTypeToClosureType(varrayTy.GetElementType()), varrayTy.size,
                modal: ty.GetModalInfo())
        } else if (let Some(pointerTy) <- (ty as CPointerType)) {
            return builder.context.GetCPointerTy(ConvertTypeToClosureType(pointerTy.GetElementType()),
                modal: ty.GetModalInfo())
        } else if (let Some(refTy) <- (ty as RefType)) {
            return builder.context.GetRefTy(ConvertTypeToClosureType(refTy.GetBaseType()))
        } else if (let Some(boxTy) <- (ty as BoxType)) {
            return builder.context.GetBoxTy(ConvertTypeToClosureType(boxTy.GetBaseType()))
        }
        CJC_ABORT()
        throw IllegalStateException("unsupported compositional type")
    }

    private func ConvertTypeToClosureType(ty: Type): Type {
        if (ty.IsPrimitive() || ty.IsInvalid() || ty.IsAny() || ty.IsVoid() || ty.IsCFunc() ||
            ty.IsCString() || ty.IsThis()) {
            return ty
        }
        if (ty.IsGeneric()) {
            let genericTy = StaticCast<GenericType>(ty)
            needConvertedGenericTys.add(genericTy)
            return ty
        }
        if (let Some(cached) <- typeConvertMap.get(ty)) {
            return cached
        }
        let converted = ConvertCompositionalType(ty)
        typeConvertMap[ty] = converted
        return converted
    }

    private func LiftGenericTypes(): Unit {
        let temp = needConvertedGenericTys.clone()
        for (ty in temp) {
            let genericTy = StaticCast<GenericType>(ty)
            let newUpperBounds = ArrayList<Type>()
            for (upperBound in genericTy.GetUpperBounds()) {
                newUpperBounds.add(ConvertTypeToClosureType(upperBound))
            }
            genericTy.SetUpperBounds(newUpperBounds)
        }
    }

    private func ConvertTypeArgs(types: ArrayList<Type>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (ty in types) {
            out.add(ConvertTypeToClosureType(ty))
        }
        return out
    }

    private func ConvertFuncType(funcTy: FuncType): Type {
        // Official ConvertFuncType (ClosureConversion.cpp:1379-1389 @63bf237b): the AutoEnv class must not
        // depend on the function type's own modal; the modal is applied to the instantiated base instead.
        let dataFuncType = StaticCast<FuncType>(builder.WithModal(funcTy, ModalInfo()))
        let autoEnvBaseDef = GetOrCreateGenericAutoEnvBaseDef(dataFuncType)
        let convertedFuncType = ConvertFuncArgsAndRetType(dataFuncType)
        let autoEnvBaseTy = builder.WithModal(InstantiateAutoEnvBaseType(autoEnvBaseDef, convertedFuncType),
            funcTy.GetModalInfo())
        return builder.context.GetRefTy(autoEnvBaseTy)
    }

    private func ConvertFuncArgsAndRetType(funcTy: FuncType): FuncType {
        let params = ArrayList<Type>()
        for (paramTy in funcTy.GetParamTypes()) {
            params.add(ConvertTypeToClosureType(paramTy))
        }
        return builder.context.GetFuncTy(params, ConvertTypeToClosureType(funcTy.GetReturnType()),
            hasVarLenParam: funcTy.HasVarArg(), isCFunc: funcTy.IsCFunc())
    }

    private func GetOrCreateAutoEnvBaseDef(funcTy: FuncType): ClassDef {
        let dataType = StaticCast<FuncType>(builder.WithModal(funcTy, ModalInfo()))
        let genericBase = GetOrCreateGenericAutoEnvBaseDef(dataType)
        if (funcTy.IsGenericRelated()) {
            return genericBase
        }
        return GetOrCreateInstAutoEnvBaseDef(dataType, genericBase)
    }

    private func GetOrCreateGenericAutoEnvBaseDef(funcTy: FuncType): ClassDef {
        let paramNum = funcTy.GetParamTypes().size
        let className = GenerateGenericBaseClassMangleName(funcTy)
        if (let Some(found) <- genericAutoEnvBaseDefs.get(className)) {
            return found
        }
        let classDef = builder.CreateClassDef(CurrentPackage().GetName(), className)
        let paramsAndRet = ArrayList<Type>()
        var idx: Int64 = 0
        while (idx < paramNum) {
            let genericTy = builder.context.GetGenericTy("ccbase_p${paramNum}_${idx}", "ccbase_p${paramNum}_${idx}")
            classDef.AddGenericTypeParam(genericTy)
            paramsAndRet.add(genericTy)
            idx++
        }
        let retTy = builder.context.GetGenericTy("ccbase_r${paramNum}", "ccbase_r${paramNum}")
        classDef.AddGenericTypeParam(retTy)
        paramsAndRet.add(retTy)
        let classTy = builder.context.GetClassTy(classDef, paramsAndRet)
        classDef.SetType(classTy)
        SetAutoEnvBaseDefAttr(classDef)
        classDef.EnableAttr(Attribute.GENERIC)
        AddClassToPackage(classDef)
        let methodArgs = ArrayList<Type>()
        let actual = funcTy.GetTypeArgs()
        for (i in 0..paramsAndRet.size) {
            methodArgs.add(builder.WithModal(paramsAndRet[i], actual[i].StripAllRefs().GetModalInfo()))
        }
        CreateVirtualFuncInAutoEnvBaseDef(classDef, GENERIC_VIRTUAL_FUNC, methodArgs)
        genericAutoEnvBaseDefs[className] = classDef
        return classDef
    }

    private func GetOrCreateInstAutoEnvBaseDef(funcTy: FuncType, superClass: ClassDef): ClassDef {
        let className = GenerateInstantiatedBaseClassMangleName(funcTy)
        if (let Some(found) <- instAutoEnvBaseDefs.get(className)) {
            return found
        }
        let classDef = builder.CreateClassDef(CurrentPackage().GetName(), className)
        let classTy = builder.context.GetClassTy(classDef, ArrayList<Type>())
        classDef.SetType(classTy)
        classDef.SetSuperClassTy(InstantiateAutoEnvBaseType(superClass, funcTy))
        SetAutoEnvBaseDefAttr(classDef)
        AddClassToPackage(classDef)
        CreateVirtualFuncInAutoEnvBaseDef(classDef, INST_VIRTUAL_FUNC, funcTy.GetTypeArgs())
        instAutoEnvBaseDefs[className] = classDef
        return classDef
    }

    private func CreateVirtualFuncInAutoEnvBaseDef(classDef: ClassDef, funcName: String,
        paramsAndRetType: ArrayList<Type>): Function {
        if (paramsAndRetType.isEmpty()) {
            throw IllegalStateException("ClosureConversion AutoEnv virtual method needs a return type")
        }
        let paramTypes = ArrayList<Type>()
        paramTypes.add(builder.context.GetRefTy(RequireClassType(classDef)))
        var idx: Int64 = 0
        while (idx + 1 < paramsAndRetType.size) {
            paramTypes.add(paramsAndRetType[idx])
            idx++
        }
        let methodTy = builder.context.GetFuncTy(paramTypes, paramsAndRetType[paramsAndRetType.size - 1])
        let suffix = if (funcName == GENERIC_VIRTUAL_FUNC) { "$vg" } else { "$vi" }
        let method = CreateCCFunction(methodTy, CC_FUNC_PREFIX + classDef.GetIdentifier() + suffix, funcName,
            genericTypeParams: ArrayList<GenericType>())
        method.EnableAttr(Attribute.ABSTRACT)
        method.EnableAttr(Attribute.PUBLIC)
        method.EnableAttr(Attribute.NO_DEBUG_INFO)
        var paramIdx: Int64 = 0
        while (paramIdx + 1 < paramsAndRetType.size) {
            builder.CreateParameter(paramTypes[paramIdx], INVALID_LOCATION, method)
            paramIdx++
        }
        classDef.AddMethod(method)
        return method
    }

    private func GetOrCreateAutoEnvImplDef(fn: Function, superClassDef: ClassDef): ClassDef {
        let className = ReplaceManglePrefixWith(fn.GetIdentifierWithoutPrefix(), CC_FUNC_IMPL_PREFIX)
        if (let Some(found) <- autoEnvImplDefs.get(className)) {
            return found
        }
        let genericMap = HashMap<String, Type>()
        let genericTypes = CreateGenericTypeParamForAutoEnvImplDef(fn)
        let classDef = CreateAutoEnvImplDef(className, genericTypes, fn, superClassDef, genericMap)
        CreateGenericOverrideMethodInAutoEnvImplDef(classDef, fn, genericMap)
        CreateInstOverrideMethodInAutoEnvImplDef(classDef, fn, genericMap)
        autoEnvImplDefs[className] = classDef
        return classDef
    }

    private func GetOrCreateAutoEnvImplDef(lambda: Lambda, superClassDef: ClassDef,
        boxedEnvs: ArrayList<Value>): ClassDef {
        let count = duplicateLambdaName.get(lambda.GetIdentifier()) ?? 0
        let className = ReplaceManglePrefixWith(lambda.GetIdentifier(), CC_LAMBDA_IMPL_PREFIX) + "$" + count.toString()
        if (let Some(found) <- autoEnvImplDefs.get(className)) {
            return found
        }
        let result = lambda.GetResult() ??
            throw IllegalStateException("ClosureConversion lambda has no result")
        let genericMap = HashMap<String, Type>()
        let genericTypes = CreateGenericTypeParamForAutoEnvImplDef(result)
        let classDef = CreateAutoEnvImplDef(className, genericTypes, result, superClassDef, genericMap)
        CreateMemberVarInAutoEnvImplDef(classDef, boxedEnvs, genericMap)
        let globalFunc = LiftLambdaToGlobalFunc(classDef, lambda, genericTypes, genericMap, boxedEnvs)
        let parentFunc = lambda.GetTopLevelFunc() ??
            throw IllegalStateException("ClosureConversion lambda has no top-level function")
        if (ContainsFunction(srcCodeImportedFuncs, parentFunc)) {
            AddClassNoDup(uselessClasses, classDef)
            AddFunctionNoDup(uselessLambda, globalFunc)
        }
        CreateGenericOverrideMethodInAutoEnvImplDef(classDef, globalFunc, genericMap)
        CreateInstOverrideMethodInAutoEnvImplDef(classDef, globalFunc, genericMap)
        autoEnvImplDefs[className] = classDef
        return classDef
    }

    private func CreateAutoEnvImplDef(className: String, genericTypes: ArrayList<GenericType>, srcFunc: Value,
        superClassDef: ClassDef, genericMap: HashMap<String, Type>): ClassDef {
        let classDef = builder.CreateClassDef(CurrentPackage().GetName(), className, "")
        let classTypeArgs = ArrayList<Type>()
        var idx: Int64 = 0
        while (idx < genericTypes.size) {
            let oldGeneric = genericTypes[idx]
            let newGeneric = builder.context.GetGenericTy(className + "_" + idx.toString(),
                oldGeneric.GetSrcCodeIdentifier())
            genericMap[GenericTypeKey(oldGeneric)] = newGeneric
            classDef.AddGenericTypeParam(newGeneric)
            classTypeArgs.add(newGeneric)
            idx++
        }
        idx = 0
        while (idx < genericTypes.size) {
            let newGeneric = (classTypeArgs[idx] as GenericType).getOrThrow()
            let newBounds = ArrayList<Type>()
            if (newGeneric.GetSrcCodeIdentifier() == GENERIC_THIS_SRC_NAME) {
                let parentCustomType = GetTopLevelFunc(srcFunc).GetParentCustomTypeDef().getOrThrow().
                    GetType().getOrThrow()
                let parentRef = builder.context.GetRefTy(parentCustomType)
                newBounds.add(SubstituteGenericTypes(parentRef, genericMap))
            } else {
                for (bound in genericTypes[idx].GetUpperBounds()) {
                    newBounds.add(SubstituteGenericTypes(bound, genericMap))
                }
            }
            newGeneric.SetUpperBounds(newBounds)
            idx++
        }
        let classTy = builder.context.GetClassTy(classDef, classTypeArgs)
        classDef.SetType(classTy)
        let superArgs = ArrayList<Type>()
        if (!superClassDef.GetGenericTypeParams().isEmpty()) {
            if (let Some(srcTy) <- srcFunc.GetType()) {
                if (let Some(funcTy) <- (srcTy as FuncType)) {
                    for (paramTy in funcTy.GetParamTypes()) {
                        superArgs.add(SubstituteGenericTypes(builder.WithModal(paramTy, ModalInfo()), genericMap))
                    }
                    superArgs.add(SubstituteGenericTypes(builder.WithModal(funcTy.GetReturnType(), ModalInfo()), genericMap))
                }
            }
        }
        classDef.SetSuperClassTy(builder.context.GetClassTy(superClassDef, superArgs))
        SetAutoEnvImplDefAttr(classDef)
        if (!classTypeArgs.isEmpty()) {
            classDef.EnableAttr(Attribute.GENERIC)
        }
        AddClassToPackage(classDef)
        return classDef
    }

    private func CreateMemberVarInAutoEnvImplDef(classDef: ClassDef, boxedEnvs: ArrayList<Value>,
        genericMap: HashMap<String, Type>): Unit {
        for (env in boxedEnvs) {
            let envTy = env.GetType() ??
                throw IllegalStateException("ClosureConversion captured value has no type")
            let memberTy = SubstituteGenericTypes(envTy, genericMap)
            let memberName = GenerateSrcCodeIdentifier(env)
            let info = MemberVarInfo(memberName, memberTy, isStatic: false, isReadOnly: false,
                rawMangledName: memberName)
            info.attributeInfo.Enable(Attribute.PUBLIC)
            classDef.AddInstanceVar(info)
        }
    }

    private func CreateGenericOverrideMethodInAutoEnvImplDef(classDef: ClassDef, srcFunc: Function,
        genericMap: HashMap<String, Type>): Function {
        let srcFuncTy = srcFunc.GetFuncType() ??
            throw IllegalStateException("ClosureConversion source function has no type")
        let srcTypeArgs = srcFuncTy.GetTypeArgs()
        if (srcFunc.IsLambda() && !srcTypeArgs.isEmpty()) {
            srcTypeArgs.remove(at: 0)
        }
        let (boxedParams, boxedRetTy) = CreateFuncTypeWithBoxType(classDef, srcTypeArgs, genericMap)
        let params = ArrayList<Type>()
        params.add(builder.context.GetRefTy(RequireClassType(classDef)))
        for (paramTy in boxedParams) {
            params.add(paramTy)
        }
        let methodTy = builder.context.GetFuncTy(params, boxedRetTy)
        let method = CreateCCFunction(methodTy, GenericOverrideFuncName(srcFunc), GENERIC_VIRTUAL_FUNC,
            genericTypeParams: ArrayList<GenericType>())
        // C++: CHIR/Transformation/ClosureConversion.cpp:1576.
        method.SetDebugLocation(if (IsArkInteropLambdaSignature(srcFunc)) {
            srcFunc.GetDebugLocation()
        } else {
            INVALID_LOCATION
        })
        SetMemberMethodAttr(method, srcFunc.TestAttr(Attribute.CONST))
        classDef.AddMethod(method)
        CreateGenericOverrideMethodBody(method, srcFunc, boxedRetTy, genericMap)
        return method
    }

    private func CreateInstOverrideMethodInAutoEnvImplDef(classDef: ClassDef, srcFunc: Function,
        genericMap: HashMap<String, Type>): Option<Function> {
        if (FuncTypeHasGenericT(srcFunc)) {
            return None
        }
        let srcFuncTy = srcFunc.GetFuncType() ??
            throw IllegalStateException("ClosureConversion source function has no type")
        let srcParams = srcFuncTy.GetParamTypes()
        let params = ArrayList<Type>()
        params.add(builder.context.GetRefTy(RequireClassType(classDef)))
        let start = if (srcFunc.IsLambda()) { 1 } else { 0 }
        var idx: Int64 = start
        while (idx < srcParams.size) {
            params.add(SubstituteGenericTypes(srcParams[idx], genericMap))
            idx++
        }
        let retTy = SubstituteGenericTypes(srcFuncTy.GetReturnType(), genericMap)
        let methodTy = builder.context.GetFuncTy(params, retTy)
        let method = CreateCCFunction(methodTy, InstOverrideFuncName(srcFunc), INST_VIRTUAL_FUNC,
            genericTypeParams: ArrayList<GenericType>())
        // C++: CHIR/Transformation/ClosureConversion.cpp:1728.
        method.SetDebugLocation(if (IsArkInteropLambdaSignature(srcFunc)) {
            srcFunc.GetDebugLocation()
        } else {
            INVALID_LOCATION
        })
        SetMemberMethodAttr(method, srcFunc.TestAttr(Attribute.CONST))
        classDef.AddMethod(method)
        CreateOverrideMethodBody(method, srcFunc, retTy, genericMap, directParamsStart: 0)
        return Some(method)
    }

    private func CreateFuncTypeWithBoxType(classDef: ClassDef, instFuncTypeArgs: ArrayList<Type>,
        genericMap: HashMap<String, Type>): (ArrayList<Type>, Type) {
        let parentFuncType = GetMethodTypeInAutoEnvGenericDef(classDef)
        let genericParamTypes = parentFuncType.GetParamTypes()
        if (genericParamTypes.isEmpty() || instFuncTypeArgs.isEmpty()) {
            throw IllegalStateException("ClosureConversion AutoEnv generic method type is malformed")
        }
        genericParamTypes.remove(at: 0)
        if (genericParamTypes.size + 1 != instFuncTypeArgs.size) {
            throw IllegalStateException("ClosureConversion AutoEnv generic method type arity mismatch")
        }
        let paramTypes = ArrayList<Type>()
        var idx: Int64 = 0
        while (idx + 1 < instFuncTypeArgs.size) {
            let paramTy = SubstituteGenericTypes(instFuncTypeArgs[idx], genericMap)
            paramTypes.add(if (VirtualParamTypeMatches(genericParamTypes[idx], paramTy)) {
                paramTy
            } else {
                CreateBoxRefTypeIfNeeded(paramTy)
            })
            idx++
        }
        var retTy = SubstituteGenericTypes(instFuncTypeArgs[instFuncTypeArgs.size - 1], genericMap)
        if (!VirtualReturnTypeMatches(retTy, parentFuncType.GetReturnType())) {
            retTy = CreateBoxRefTypeIfNeeded(retTy)
        }
        return (paramTypes, retTy)
    }

    private func GetMethodTypeInAutoEnvGenericDef(def: ClassDef): FuncType {
        // ClosureConversion.cpp:371 GetMethodTypeInAutoEnvGenericDef: def.GetType()->IsAutoEnvGenericBase().
        if (def.GetType().getOrThrow().IsAutoEnvGenericBase()) {
            let methods = def.GetMethods()
            if (methods.size != 1) {
                throw IllegalStateException("ClosureConversion AutoEnv generic base must have one method")
            }
            return methods[0].GetFuncType() ??
                throw IllegalStateException("ClosureConversion AutoEnv generic base method has no type")
        }
        let superDef = def.GetSuperClassDef() ??
            throw IllegalStateException("ClosureConversion AutoEnv generic base not found")
        return GetMethodTypeInAutoEnvGenericDef(superDef)
    }

    private func CreateBoxRefTypeIfNeeded(ty: Type): Type {
        if (ty.IsRef()) {
            return ty
        }
        return builder.context.GetRefTy(builder.context.GetBoxTy(ty))
    }

    private func VirtualParamTypeMatches(left: Type, right: Type): Bool {
        if ((left.IsGeneric() || left.IsRef() || left.IsCJFunc()) &&
            (right.IsGeneric() || right.IsRef() || right.IsCJFunc())) {
            return true
        }
        return TypeShapeMatches(left, right)
    }

    private func VirtualReturnTypeMatches(left: Type, right: Type): Bool {
        if (left.IsGeneric() && right.IsGeneric()) {
            return true
        }
        if ((left.IsRef() || left.IsCJFunc()) && (right.IsRef() || right.IsCJFunc())) {
            return true
        }
        return TypeShapeMatches(left, right)
    }

    private func TypeShapeMatches(left: Type, right: Type): Bool {
        if (left.GetTypeKind() != right.GetTypeKind()) {
            return false
        }
        let leftArgs = left.GetTypeArgs()
        let rightArgs = right.GetTypeArgs()
        if (leftArgs.size != rightArgs.size) {
            return false
        }
        var idx: Int64 = 0
        while (idx < leftArgs.size) {
            if (!TypeShapeMatches(leftArgs[idx], rightArgs[idx])) {
                return false
            }
            idx++
        }
        return true
    }

    private func CreateGenericOverrideMethodBody(method: Function, srcFunc: Function, methodRetTy: Type,
        genericMap: HashMap<String, Type>): Unit {
        let body = builder.CreateBlockGroup(method)
        method.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let methodTy = method.GetFuncType() ??
            throw IllegalStateException("ClosureConversion override method has no type")
        for (paramTy in methodTy.GetParamTypes()) {
            builder.CreateParameter(paramTy, INVALID_LOCATION, method)
        }
        let createdAllocate1062 = builder.CreateAllocate(builder.context.GetRefTy(methodRetTy), methodRetTy, entry)
        entry.AppendExpression(createdAllocate1062)
        let retSlot = RequireResult(createdAllocate1062)
        method.SetReturnValue(retSlot)

        let srcFuncTy = srcFunc.GetFuncType() ??
            throw IllegalStateException("ClosureConversion source function has no type")
        let expectedParamTypes = srcFuncTy.GetParamTypes()
        var idx: Int64 = 0
        while (idx < expectedParamTypes.size) {
            expectedParamTypes[idx] = SubstituteGenericTypes(expectedParamTypes[idx], genericMap)
            idx++
        }

        let params = method.GetParams()
        let applyArgs = ArrayList<Value>()
        let offset = if (srcFunc.IsLambda()) { 0 } else { 1 }
        idx = offset
        while (idx < params.size) {
            let expectedTy = expectedParamTypes[idx - offset]
            let paramTy = params[idx].GetType() ??
                throw IllegalStateException("ClosureConversion parameter has no type")
            if (paramTy.IsCJFunc()) {
                CJC_ASSERT(expectedTy == paramTy)
                let createdTypeCast1084 = builder.CreateClassStaticCast(paramTy, params[idx], entry)
                entry.AppendExpression(createdTypeCast1084)
                applyArgs.add(RequireResult(createdTypeCast1084))
            } else {
                let (arg, expressions) = TypeCastOrBoxIfNeeded(params[idx], expectedTy, builder, entry, INVALID_LOCATION)
                entry.AppendExpressions(expressions)
                applyArgs.add(arg)
            }
            idx++
        }

        let applyRetTy = SubstituteGenericTypes(srcFuncTy.GetReturnType(), genericMap)
        let apply = builder.CreateApply(applyRetTy, srcFunc, FuncCallContext(args: applyArgs,
            instTypeArgs: CreateSubstitutedInstTypeArgs(srcFunc, genericMap),
            thisType: CreateSubstitutedThisType(srcFunc, genericMap)), entry)
        entry.AppendExpression(apply)
        // C++: CHIR/Transformation/ClosureConversion.cpp:1699-1701.
        if (IsArkInteropLambdaSignature(srcFunc)) {
            apply.SetDebugLocation(srcFunc.GetDebugLocation())
        }
        let (applyResult, expressions) = TypeCastOrBoxIfNeeded(RequireResult(apply), methodRetTy, builder, entry, INVALID_LOCATION)
        entry.AppendExpressions(expressions)
        let createdStore1100 = builder.CreateStore(applyResult, retSlot, entry)
        entry.AppendExpression(createdStore1100)
        let createdExit1101 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit1101)
    }

    private func CreateOverrideMethodBody(method: Function, srcFunc: Function, retTy: Type,
        genericMap: HashMap<String, Type>, directParamsStart!: Int64): Unit {
        let body = builder.CreateBlockGroup(method)
        method.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let methodTy = method.GetFuncType() ??
            throw IllegalStateException("ClosureConversion override method has no type")
        for (paramTy in methodTy.GetParamTypes()) {
            builder.CreateParameter(paramTy, INVALID_LOCATION, method)
        }
        let createdAllocate1115 = builder.CreateAllocate(builder.context.GetRefTy(retTy), retTy, entry)
        entry.AppendExpression(createdAllocate1115)
        let retSlot = RequireResult(createdAllocate1115)
        method.SetReturnValue(retSlot)
        let applyArgs = ArrayList<Value>()
        if (srcFunc.IsLambda()) {
            applyArgs.add(method.GetParam(0))
        }
        var idx: Int64 = directParamsStart + 1
        while (idx < method.GetNumOfParams()) {
            applyArgs.add(method.GetParam(idx))
            idx++
        }
        let apply = builder.CreateApply(retTy, srcFunc, FuncCallContext(args: applyArgs,
            instTypeArgs: CreateSubstitutedInstTypeArgs(srcFunc, genericMap),
            thisType: CreateSubstitutedThisType(srcFunc, genericMap)), entry)
        entry.AppendExpression(apply)
        // C++: CHIR/Transformation/ClosureConversion.cpp:1768-1770.
        if (IsArkInteropLambdaSignature(srcFunc)) {
            apply.SetDebugLocation(srcFunc.GetDebugLocation())
        }
        let createdStore1133 = builder.CreateStore(RequireResult(apply), retSlot, entry)
        entry.AppendExpression(createdStore1133)
        let createdExit1134 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit1134)
    }

    private func CreateSubstitutedInstTypeArgs(srcFunc: Function,
        genericMap: HashMap<String, Type>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (ty in srcFunc.GetGenericTypeParams()) {
            out.add(SubstituteGenericTypes(ty, genericMap))
        }
        return out
    }

    private func CreateSubstitutedThisType(srcFunc: Function,
        genericMap: HashMap<String, Type>): Option<Type> {
        if (let Some(thisTy) <- srcFunc.GetParentCustomTypeOrExtendedType()) {
            return Some(SubstituteGenericTypes(thisTy, genericMap))
        }
        return None
    }

    private func LiftLambdaToGlobalFunc(classDef: ClassDef, lambda: Lambda, genericTypeParams: ArrayList<GenericType>,
        genericMap: HashMap<String, Type>, capturedValues: ArrayList<Value>): Function {
        let lambdaTy = lambda.GetFuncType() ??
            throw IllegalStateException("ClosureConversion lambda has no function type")
        let params = ArrayList<Type>()
        params.add(builder.context.GetRefTy(RequireClassType(classDef)))
        for (paramTy in lambdaTy.GetParamTypes()) {
            params.add(SubstituteGenericTypes(paramTy, genericMap))
        }
        let retTy = SubstituteGenericTypes(lambdaTy.GetReturnType(), genericMap)
        let funcTy = builder.context.GetFuncTy(params, retTy)
        let convertedGenericParams = ArrayList<GenericType>()
        for (genericTy in genericTypeParams) {
            if (let Some(mappedTy) <- genericMap.get(GenericTypeKey(genericTy))) {
                if (let Some(newTy) <- (mappedTy as GenericType)) {
                    convertedGenericParams.add(newTy)
                }
            }
        }
        let globalFunc = CreateCCFunction(funcTy, GenerateGlobalFuncIdentifier(lambda), lambda.GetSrcCodeIdentifier(),
            genericTypeParams: convertedGenericParams)
        globalFunc.SetDebugLocation(lambda.GetDebugLocation())
        SetLiftedLambdaAttr(globalFunc, lambda)
        let sigInfo = FuncSigInfo(lambdaTy, funcName: lambda.GetSrcCodeIdentifier(),
            genericTypeParams: lambda.GetGenericTypeParams())
        globalFunc.SetOriginalLambdaInfo(sigInfo)
        if (let Some(parentFunc) <- lambda.GetTopLevelFunc()) {
            globalFunc.InheritIDFromFunc(parentFunc)
        }
        let thisParam = builder.CreateParameter(params[0], INVALID_LOCATION, globalFunc)
        thisParam.SetSrcCodeIdentifier("$env")
        for (param in lambda.GetParams()) {
            param.SetOwnerFunc(globalFunc)
            globalFunc.AddParam(param)
            if (let Some(paramTy) <- param.GetType()) {
                param.SetType(SubstituteGenericTypes(paramTy, genericMap))
            }
        }
        let body = lambda.GetBody() ??
            throw IllegalStateException("ClosureConversion lambda has no body")
        ReplaceThisTypeInApplyAndInvoke(lambda, convertedGenericParams)
        globalFunc.InitBody(body)
        if (let Some(retValue) <- lambda.GetReturnValue()) {
            globalFunc.SetReturnValue(retValue)
        }
        var envParamDebug: Option<Expression> = None
        if (classDef.GetAllInstanceVarNum() != 0) {
            let debugExpr = builder.CreateDebug(builder.context.GetUnitTy(), thisParam, "$env",
                globalFunc.GetEntryBlock().getOrThrow())
            globalFunc.GetEntryBlock().getOrThrow().InsertExprIntoHead(debugExpr)
            envParamDebug = Some(debugExpr)
        }
        ReplaceEnvVarWithMemberVar(capturedValues, envParamDebug, globalFunc, thisParam)
        if (let Some(param) <- lambda.GetParamDftValHostParam()) {
            globalFunc.SetParamDftValHostParam(param)
        }
        // Mirror C++ LiftLambdaToGlobalFunc step 3 (ClosureConversion.cpp:2008-2028):
        // traverse the lifted body and re-map the original generics (e.g. the
        // enclosing func's `T`) to the lifted func's own generic params, so the
        // body's stored types match the new signature and instantiate correctly.
        ConvertBlockGroupTypesWithGenericMap(globalFunc.GetBody().getOrThrow(), genericMap)
        for (param in globalFunc.GetParams()) {
            ConvertValueTypeWithGenericMap(param, genericMap)
        }
        if (let Some(retValue) <- globalFunc.GetReturnValue()) {
            ConvertValueTypeWithGenericMap(retValue, genericMap)
        }
        convertedCache[lambda.nodeId] = globalFunc
        return globalFunc
    }

    private func ConvertBlockGroupTypesWithGenericMap(group: BlockGroup,
        genericMap: HashMap<String, Type>): Unit {
        for (block in group.GetBlocks()) {
            for (expr in block.GetExpressions()) {
                ConvertExpressionTypesWithGenericMap(expr, genericMap)
                for (subGroup in expr.GetBlockGroups()) {
                    ConvertBlockGroupTypesWithGenericMap(subGroup, genericMap)
                }
            }
        }
    }

    private func ConvertExpressionTypesWithGenericMap(expr: Expression,
        genericMap: HashMap<String, Type>): Unit {
        if (let Some(result) <- expr.GetResult()) {
            ConvertValueTypeWithGenericMap(result, genericMap)
        }
        if (let Some(allocate) <- (expr as AllocateBase)) {
            allocate.SetType(SubstituteGenericTypes(allocate.GetType(), genericMap))
        } else if (let Some(rawArrayAllocate) <- (expr as RawArrayAllocateBase)) {
            rawArrayAllocate.SetElementType(SubstituteGenericTypes(rawArrayAllocate.GetElementType(), genericMap))
        } else if (let Some(getRTTIStatic) <- (expr as GetRTTIStatic)) {
            getRTTIStatic.SetRTTIType(SubstituteGenericTypes(getRTTIStatic.GetRTTIType(), genericMap))
        } else if (let Some(instanceOfExpr) <- (expr as InstanceOf)) {
            instanceOfExpr.SetTestedType(SubstituteGenericTypes(instanceOfExpr.GetType(), genericMap))
        }
        if (let Some(call) <- (expr as FuncCall)) {
            if (let Some(thisTy) <- call.GetThisType()) {
                call.SetThisType(SubstituteGenericTypes(thisTy, genericMap))
            }
            call.SetInstantiatedTypeArgs(SubstituteGenericTypeArgs(call.GetInstantiatedTypeArgs(), genericMap))
        }
        if (let Some(callWithException) <- (expr as FuncCallWithException)) {
            if (let Some(thisTy2) <- callWithException.GetThisType()) {
                callWithException.SetThisType(SubstituteGenericTypes(thisTy2, genericMap))
            }
            callWithException.SetInstantiatedTypeArgs(
                SubstituteGenericTypeArgs(callWithException.GetInstantiatedTypeArgs(), genericMap))
        }
        // Intrinsics carry type arguments but are not FuncCall subclasses.
        // Lift their lexical generics together with the body/signature so
        // codegen can resolve them from the lifted function's TypeInfo params.
        if (let Some(intrinsic) <- (expr as Intrinsic)) {
            intrinsic.SetInstantiatedTypeArgs(
                SubstituteGenericTypeArgs(intrinsic.GetInstantiatedTypeArgs(), genericMap))
        }
        if (let Some(tryIntrinsic) <- (expr as TryIntrinsic)) {
            tryIntrinsic.SetInstantiatedTypeArgs(
                SubstituteGenericTypeArgs(tryIntrinsic.GetInstantiatedTypeArgs(), genericMap))
        }
    }

    // Mirror C++ ReplaceThisTypeInApplyAndInvoke
    // (src/CHIR/Transformation/ClosureConversion.cpp:464-482).
    private func ReplaceThisTypeInApplyAndInvoke(lambda: Lambda, genericTypeParams: ArrayList<GenericType>): Unit {
        let result = lambda.GetResult() ??
            throw IllegalStateException("ClosureConversion lambda has no result")
        if (!NeedAddThisType(result)) {
            return
        }
        CJC_ASSERT(!genericTypeParams.isEmpty())
        let thisType = genericTypeParams[0]
        let body = lambda.GetBody() ??
            throw IllegalStateException("ClosureConversion lambda has no body")
        ConvertBlockGroupThisTypes(body, thisType)
    }

    private func ConvertBlockGroupThisTypes(group: BlockGroup, thisType: Type): Unit {
        for (block in group.GetBlocks()) {
            for (expr in block.GetExpressions()) {
                ConvertExpressionThisTypes(expr, thisType)
                for (subGroup in expr.GetBlockGroups()) {
                    ConvertBlockGroupThisTypes(subGroup, thisType)
                }
            }
        }
    }

    private func ConvertExpressionThisTypes(expr: Expression, thisType: Type): Unit {
        if (let Some(result) <- expr.GetResult()) {
            ConvertValueThisType(result, thisType)
        }
        if (let Some(allocate) <- (expr as AllocateBase)) {
            allocate.SetType(ReplaceThisTypeToConcreteType(allocate.GetType(), thisType, builder))
        } else if (let Some(instanceOfExpr) <- (expr as InstanceOf)) {
            instanceOfExpr.SetTestedType(ReplaceThisTypeToConcreteType(instanceOfExpr.GetType(), thisType, builder))
        } else if (let Some(rawArrayAllocate) <- (expr as RawArrayAllocateBase)) {
            rawArrayAllocate.SetElementType(ReplaceThisTypeToConcreteType(rawArrayAllocate.GetElementType(), thisType,
                builder))
        } else if (let Some(getRTTIStatic) <- (expr as GetRTTIStatic)) {
            getRTTIStatic.SetRTTIType(ReplaceThisTypeToConcreteType(getRTTIStatic.GetRTTIType(), thisType, builder))
        }
        if (let Some(call) <- (expr as FuncCall)) {
            ConvertFuncCallThisTypes(call, thisType)
        }
        if (let Some(callWithException) <- (expr as FuncCallWithException)) {
            ConvertFuncCallWithExceptionThisTypes(callWithException, thisType)
        }
        if (let Some(constant) <- (expr as Constant)) {
            ConvertValueThisType(constant.GetValue(), thisType)
        }
        if (let Some(intrinsic) <- (expr as Intrinsic)) {
            intrinsic.SetInstantiatedTypeArgs(ConvertTypeArgsWithThisType(intrinsic.GetInstantiatedTypeArgs(), thisType))
        }
        if (let Some(tryIntrinsic) <- (expr as TryIntrinsic)) {
            tryIntrinsic.SetInstantiatedTypeArgs(
                ConvertTypeArgsWithThisType(tryIntrinsic.GetInstantiatedTypeArgs(), thisType))
        }
        if (let Some(getInstantiateValue) <- (expr as GetInstantiateValue)) {
            let instantiateTypes = getInstantiateValue.GetInstantiateTypesRef()
            var idx: Int64 = 0
            while (idx < instantiateTypes.size) {
                instantiateTypes[idx] = ReplaceThisTypeToConcreteType(instantiateTypes[idx], thisType, builder)
                idx++
            }
        }
        if (let Some(lambdaExpr) <- (expr as Lambda)) {
            if (let Some(lambdaTy) <- lambdaExpr.GetFuncType()) {
                lambdaExpr.SetFuncType(ConvertFuncParamsAndRetTypeWithThisType(lambdaTy, thisType))
            }
            for (param in lambdaExpr.GetParams()) {
                ConvertValueThisType(param, thisType)
            }
        }
    }

    private func ConvertFuncCallThisTypes(call: FuncCall, thisType: Type): Unit {
        if (let Some(rawThisTy) <- call.GetThisType()) {
            call.SetThisType(ReplaceThisTypeToConcreteType(rawThisTy, thisType, builder))
        }
        call.SetInstantiatedTypeArgs(ConvertTypeArgsWithThisType(call.GetInstantiatedTypeArgs(), thisType))
    }

    private func ConvertFuncCallWithExceptionThisTypes(call: FuncCallWithException, thisType: Type): Unit {
        if (let Some(rawThisTy) <- call.GetThisType()) {
            call.SetThisType(ReplaceThisTypeToConcreteType(rawThisTy, thisType, builder))
        }
        call.SetInstantiatedTypeArgs(ConvertTypeArgsWithThisType(call.GetInstantiatedTypeArgs(), thisType))
    }

    private func ConvertFuncParamsAndRetTypeWithThisType(funcTy: FuncType, thisType: Type): FuncType {
        let params = ArrayList<Type>()
        for (paramTy in funcTy.GetParamTypes()) {
            params.add(ReplaceThisTypeToConcreteType(paramTy, thisType, builder))
        }
        return builder.context.GetFuncTy(params, ReplaceThisTypeToConcreteType(funcTy.GetReturnType(), thisType, builder),
            hasVarLenParam: funcTy.HasVarArg(), isCFunc: funcTy.IsCFunc(), modal: funcTy.modal)
    }

    private func ConvertTypeArgsWithThisType(args: ArrayList<Type>, thisType: Type): ArrayList<Type> {
        let converted = ArrayList<Type>()
        for (arg in args) {
            converted.add(ReplaceThisTypeToConcreteType(arg, thisType, builder))
        }
        return converted
    }

    private func ConvertValueThisType(value: Value, thisType: Type): Unit {
        if (let Some(valueTy) <- value.GetType()) {
            value.SetType(ReplaceThisTypeToConcreteType(valueTy, thisType, builder))
        }
    }

    private func ConvertValueTypeWithGenericMap(value: Value, genericMap: HashMap<String, Type>): Unit {
        if (value.AsFunction().isSome()) {
            return
        }
        if (let Some(valueTy) <- value.GetType()) {
            value.SetType(SubstituteGenericTypes(valueTy, genericMap))
        }
    }

    private func LiftNestedFunctionWithCFuncType(lambda: Lambda): Unit {
        let result = lambda.GetResult() ??
            throw IllegalStateException("ClosureConversion CFunc lambda has no result")
        let resultTy = result.GetType() ??
            throw IllegalStateException("ClosureConversion CFunc lambda result has no type")
        let funcTy = (resultTy as FuncType) ??
            throw IllegalStateException("ClosureConversion CFunc lambda result is not a function type")
        let globalFunc = CreateCCFunction(funcTy, GenerateGlobalFuncIdentifier(lambda), lambda.GetSrcCodeIdentifier(),
            genericTypeParams: lambda.GetGenericTypeParams())
        globalFunc.SetDebugLocation(result.GetDebugLocation())
        SetLiftedLambdaAttr(globalFunc, lambda)
        let sigInfo = FuncSigInfo(lambda.GetFuncType().getOrThrow(), funcName: lambda.GetSrcCodeIdentifier(),
            genericTypeParams: lambda.GetGenericTypeParams())
        globalFunc.SetOriginalLambdaInfo(sigInfo)
        if (let Some(parentFunc) <- lambda.GetTopLevelFunc()) {
            globalFunc.InheritIDFromFunc(parentFunc)
        }
        for (param in lambda.GetParams()) {
            param.SetOwnerFunc(globalFunc)
            globalFunc.AddParam(param)
        }
        let body = lambda.GetBody() ??
            throw IllegalStateException("ClosureConversion CFunc lambda has no body")
        globalFunc.InitBody(body)
        if (let Some(retValue) <- lambda.GetReturnValue()) {
            globalFunc.SetReturnValue(retValue)
        }
        let users = result.GetUsers()
        for (user in users) {
            user.ReplaceOperand(result, globalFunc)
        }
        convertedCache[lambda.nodeId] = globalFunc
        lambda.DetachLiftedBodyAndRemoveSelf()
    }

    private func ReplaceEnvVarWithMemberVar(capturedValues: ArrayList<Value>, firstExpr: Option<Expression>,
        globalFunc: Function, thisParam: Value): Unit {
        let entry = globalFunc.GetEntryBlock() ??
            throw IllegalStateException("ClosureConversion lifted function has no entry block")
        var lastExpr = firstExpr
        var capturedIndex: UInt64 = 0u64
        for (captured in capturedValues) {
            let capturedTy = captured.GetType() ??
                throw IllegalStateException("ClosureConversion captured value has no type")
            let fieldRefTy = if (IsMutableVarType(captured)) {
                capturedTy
            } else {
                builder.context.GetRefTy(capturedTy)
            }
            let path = ArrayList<UInt64>()
            path.add(capturedIndex)
            let fieldRef = builder.CreateGetElementRef(fieldRefTy, thisParam, path, entry)
            if (let Some(prev) <- lastExpr) {
                fieldRef.MoveAfter(prev)
            } else {
                entry.InsertExprIntoHead(fieldRef)
            }
            let loaded = builder.CreateLoad(capturedTy, RequireResult(fieldRef), entry)
            loaded.MoveAfter(fieldRef)
            lastExpr = Some(loaded)
            let loadedValue = RequireResult(loaded)
            let users = captured.GetUsers()
            for (user in users) {
                if (let Some(owner) <- user.GetTopLevelFunc()) {
                    if (owner.nodeId == globalFunc.nodeId && user.nodeId != fieldRef.nodeId && user.nodeId != loaded.nodeId) {
                        user.ReplaceOperand(captured, loadedValue)
                    }
                }
            }
            capturedIndex++
        }
    }

    private func ReplaceUserPoint(fn: Function, user: Expression, autoEnvImplDef: ClassDef): Unit {
        let parent = user.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion function user has no parent block")
        let envs = ArrayList<Value>()
        let obj = CreateAutoEnvImplObject(parent, RequireClassType(autoEnvImplDef), envs, user, fn)
        let curClassTy = (((obj.GetType().getOrThrow() as RefType).getOrThrow().GetBaseType() as ClassType).getOrThrow())
        let superClassTy = curClassTy.GetSuperClassTy(builder: builder).getOrThrow()
        let superClassRefTy = builder.context.GetRefTy(ClosureClassView(superClassTy, curClassTy))
        let castToBaseType = builder.CreateClassStaticCast(superClassRefTy, obj, parent)
        castToBaseType.MoveBefore(user)
        let converted = CastTypeFromAutoEnvRefToFuncType(fn.GetFuncType().getOrThrow(),
            RequireResult(castToBaseType), user,
            GetOutDefDeclaredTypes(fn))
        user.ReplaceOperand(fn, converted)
    }

    private func ReplaceUserPoint(lambda: Lambda, user: Expression, envs: ArrayList<Value>,
        autoEnvImplDef: ClassDef): Unit {
        let parent = user.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion lambda user has no parent block")
        let result = lambda.GetResult() ??
            throw IllegalStateException("ClosureConversion lambda has no result")
        let globalFunc = convertedCache.get(lambda.nodeId) ??
            throw IllegalStateException("ClosureConversion lambda was not lifted")
        var autoEnvObj: Value
        if (let Some(owner) <- user.GetTopLevelFunc()) {
            if (owner.nodeId == globalFunc.nodeId) {
                autoEnvObj = globalFunc.GetParam(0)
            } else {
                autoEnvObj = CreateAutoEnvImplObject(parent, RequireClassType(autoEnvImplDef), envs, user, result)
            }
        } else {
            autoEnvObj = CreateAutoEnvImplObject(parent, RequireClassType(autoEnvImplDef), envs, user, result)
        }
        if (let Some(apply) <- (user as Apply)) {
            if (apply.GetCallee().nodeId == result.nodeId) {
                let methods = autoEnvImplDef.GetMethods()
                let method = methods[methods.size - 1]
                let args = apply.GetArgs()
                args.add(autoEnvObj, at: 0)
                let retTy = apply.GetResultType() ??
                    throw IllegalStateException("ClosureConversion apply has no result type")
                let newApply = builder.CreateApply(retTy, method, FuncCallContext(args: args,
                    thisType: autoEnvObj.GetType()), parent)
                newApply.SetDebugLocation(apply.GetDebugLocation())
                apply.ReplaceWith(newApply)
                return
            }
        }
        if (let Some(tryApply) <- (user as TryApply)) {
            if (tryApply.GetCallee().nodeId == result.nodeId) {
                let methods = autoEnvImplDef.GetMethods()
                let method = methods[methods.size - 1]
                let args = tryApply.GetArgs()
                args.add(autoEnvObj, at: 0)
                let retTy = tryApply.GetResultType() ??
                    throw IllegalStateException("ClosureConversion apply-with-exception has no result type")
                let newApply = builder.CreateTryApply(retTy, method, FuncCallContext(args: args,
                    thisType: autoEnvObj.GetType()), tryApply.GetSuccessBlock(),
                    tryApply.GetErrorBlock(), parent)
                newApply.SetDebugLocation(tryApply.GetDebugLocation())
                tryApply.ReplaceWith(newApply)
                return
            }
        }
        let converted = CastTypeFromAutoEnvRefToFuncType((result.GetType().getOrThrow() as FuncType).getOrThrow(),
            autoEnvObj, user, GetOutDefDeclaredTypes(result))
        user.ReplaceOperand(result, converted)
    }

    private func ClosureClassView(dataType: ClassType, source: Type): ClassType {
        return (builder.WithModal(dataType, source.StripAllRefs().GetModalInfo()) as ClassType).getOrThrow()
    }

    private func CreateAutoEnvImplObject(parent: Block, autoEnvImplType: ClassType, envs: ArrayList<Value>,
        user: Expression, srcFunc: Value): LocalVar {
        let instantiateClassTy = ClosureClassView(GenerateInstantiatedClassType(autoEnvImplType, user, srcFunc),
            srcFunc.GetType().getOrThrow())
        let refType = builder.context.GetRefTy(instantiateClassTy)
        let allocate = builder.CreateAllocate(refType, instantiateClassTy, parent)
        let obj = RequireResult(allocate)
        // Allocate early enough for recursion without hoisting out of an inlined exclave.
        // Boundaries in a predecessor already dominate this block; keep any preceding
        // boundary in this block on the same side of the allocation as the original use.
        var boundary: Option<Expression> = None
        if (instantiateClassTy.IsLocalRegion()) {
            for (expr in parent.GetExpressions()) {
                if (refEq(expr, user)) { break }
                if (expr.GetExprKind() == ExprKind.START_REGION || expr.GetExprKind() == ExprKind.END_REGION) {
                    boundary = expr
                }
            }
        }
        if (let Some(start) <- boundary) { allocate.MoveAfter(start) }
        else { parent.InsertExprIntoHead(allocate) }

        var idx: UInt64 = 0u64
        for (env in envs) {
            let path = ArrayList<UInt64>()
            path.add(idx)
            let store = builder.CreateStoreElementRef(env, obj, path, parent)
            store.MoveBefore(user)
            idx++
        }
        return obj
    }

    // Mirror C++ ClosureConversion::GenerateInstantiatedClassType
    // (src/CHIR/Transformation/ClosureConversion.cpp:1011-1054). The AutoEnv impl
    // class is declared over the generic params visible at the closure-creation
    // site (outer-scope decl + func itself). The allocation must bind those
    // params to the concrete type args in scope so that, after generic
    // instantiation, the env allocation specializes to the captured concrete type.
    private func GenerateInstantiatedClassType(autoEnvImplType: ClassType, user: Expression,
        srcFunc: Value): ClassType {
        let autoEnvInstTypeArgs = ArrayList<Type>()
        for (genericTy in GetVisiableGenericTypes(srcFunc)) {
            autoEnvInstTypeArgs.add(genericTy)
        }
        if (let Some(giv) <- (user as GetInstantiateValue)) {
            let givInstTypes = giv.GetInstantiateTypes()
            let funcGenericParamNum = GetFuncGenericTypeParamNum(srcFunc)
            CJC_ASSERT(funcGenericParamNum <= autoEnvInstTypeArgs.size)
            CJC_ASSERT(funcGenericParamNum <= givInstTypes.size)
            let instArgsOffset = autoEnvInstTypeArgs.size - funcGenericParamNum
            let givInstTysOffset = givInstTypes.size - funcGenericParamNum
            var idx: Int64 = 0
            while (idx < funcGenericParamNum) {
                autoEnvInstTypeArgs[instArgsOffset + idx] = givInstTypes[givInstTysOffset + idx]
                idx++
            }
            let instTypeParams = GetInstTypeParamsForCustomTypeDef(givInstTypes, srcFunc)
            idx = 0
            while (idx < instTypeParams.size) {
                autoEnvInstTypeArgs[idx] = instTypeParams[idx]
                idx++
            }
        } else if (let Some(apply) <- (user as Apply)) {
            if (apply.GetCallee().nodeId == srcFunc.nodeId) {
                OverlayInstantiatedTypeArgs(autoEnvInstTypeArgs, apply.GetInstantiatedTypeArgs())
            }
        } else if (let Some(awe) <- (user as TryApply)) {
            if (awe.GetCallee().nodeId == srcFunc.nodeId) {
                OverlayInstantiatedTypeArgs(autoEnvInstTypeArgs, awe.GetInstantiatedTypeArgs())
            }
        }
        if (NeedAddThisType(srcFunc)) {
            autoEnvInstTypeArgs.add(builder.context.GetThisTy(), at: 0)
        }
        CJC_ASSERT(autoEnvImplType.GetGenericArgs().size == autoEnvInstTypeArgs.size)
        return builder.context.GetClassTy(autoEnvImplType.GetClassDef(), autoEnvInstTypeArgs)
    }

    private func OverlayInstantiatedTypeArgs(autoEnvInstTypeArgs: ArrayList<Type>,
        partInstTys: ArrayList<Type>): Unit {
        if (autoEnvInstTypeArgs.size < partInstTys.size) {
            return
        }
        let offset = autoEnvInstTypeArgs.size - partInstTys.size
        var i = offset
        var j = 0
        while (i < autoEnvInstTypeArgs.size) {
            autoEnvInstTypeArgs[i] = partInstTys[j]
            i++
            j++
        }
    }

    private func GetFuncGenericTypeParamNum(srcFunc: Value): Int64 {
        if (let Some(fn) <- srcFunc.AsFunction()) {
            return fn.GetGenericTypeParams().size
        }
        let local = srcFunc.AsLocalVar() ??
            throw IllegalStateException("ClosureConversion generic-param source is not a function or lambda result")
        let lambda = (local.GetExpr().getOrThrow() as Lambda).getOrThrow()
        return lambda.GetGenericTypeParams().size
    }

    private func GetInstTypeParamsForCustomTypeDef(givInstTypes: ArrayList<Type>,
        srcFunc: Value): ArrayList<Type> {
        let result = ArrayList<Type>()
        let memberFunc = srcFunc.AsFunction() ?? GetTopLevelFunc(srcFunc)
        let parentCustomTypeDef = memberFunc.GetParentCustomTypeDef() ?? return result
        if (let Some(extendDef) <- (parentCustomTypeDef as ExtendDef)) {
            let extendedType = extendDef.GetExtendedType() ??
                throw IllegalStateException("ClosureConversion extend def has no extended type")
            let genericTypeArgs = extendedType.GetTypeArgs()
            CJC_ASSERT(genericTypeArgs.size <= givInstTypes.size)
            let genericMap = HashMap<GenericType, Type>()
            var idx: Int64 = 0
            while (idx < genericTypeArgs.size) {
                let newMap = genericTypeArgs[idx].CalculateGenericTyMapping(givInstTypes[idx])
                CJC_ASSERT(newMap[0])
                for ((key, value) in newMap[1]) {
                    if (!genericMap.contains(key)) {
                        genericMap[key] = value
                    }
                }
                idx++
            }
            for (ty in extendDef.GetGenericTypeParams()) {
                result.add(genericMap.get(ty).getOrThrow())
            }
            return result
        }
        let offset = parentCustomTypeDef.GetGenericTypeParams().size
        CJC_ASSERT(offset <= givInstTypes.size)
        var idx2: Int64 = 0
        while (idx2 < offset) {
            result.add(givInstTypes[idx2])
            idx2++
        }
        return result
    }

    // Mirror C++ NeedAddThisType (src/CHIR/Transformation/ClosureConversion.cpp:192-211):
    // only a lambda whose enclosing member method lives in an inheritable class
    // needs a leading `This` type arg.
    private func NeedAddThisType(srcFunc: Value): Bool {
        let local = srcFunc.AsLocalVar() ?? return false
        let expr = local.GetExpr() ?? return false
        let lambda = (expr as Lambda) ?? return false
        if (IsCFuncOrInCFunc(lambda)) {
            return false
        }
        let topLevelFunc = local.GetTopLevelFunc() ?? return false
        let outerDecl = topLevelFunc.GetOuterDeclaredOrExtendedDef() ?? return false
        if (outerDecl.IsEnum() || outerDecl.IsStruct()) {
            return false
        }
        return outerDecl.CanBeInherited()
    }

    private func RemoveGetInstantiateValue(maybeGetInsValue: ArrayList<Expression>): Unit {
        for (expr in maybeGetInsValue) {
            if (let Some(getInsValue) <- (expr as GetInstantiateValue)) {
                let op = getInsValue.GetGenericResult()
                let getInsResult = getInsValue.GetResult() ??
                    throw IllegalStateException("ClosureConversion GetInstantiateValue has no result")
                let users = getInsResult.GetUsers()
                for (user in users) {
                    user.ReplaceOperand(getInsResult, op)
                }
                getInsValue.RemoveSelfFromBlock()
            }
        }
    }

    private func CastTypeFromAutoEnvRefToFuncType(srcFuncType: FuncType, autoEnvObj: Value, user: Expression,
        genericTypeParams: ArrayList<Type>): Value {
        var unboxRetTy = RemoveBoxTypeShellIfNeed(srcFuncType)
        if (let Some(giv) <- (user as GetInstantiateValue)) {
            let allInstTypes = giv.GetInstantiateTypes()
            let replaceMap = HashMap<Int64, Type>()
            CJC_ASSERT(allInstTypes.size >= genericTypeParams.size)
            let offset = allInstTypes.size - genericTypeParams.size
            var instIdx = offset
            var genericIdx: Int64 = 0
            while (instIdx < allInstTypes.size) {
                if (let Some(genericTy) <- (genericTypeParams[genericIdx] as GenericType)) {
                    replaceMap[genericTy.objectId] = allInstTypes[instIdx]
                }
                instIdx++
                genericIdx++
            }
            unboxRetTy = ReplaceRawGenericArgType(unboxRetTy, replaceMap, builder)
        } else {
            let autoEnvObjTy = (autoEnvObj.GetType().getOrThrow() as RefType).getOrThrow().GetBaseType()
            unboxRetTy = GetFuncTypeWithoutThisPtrFromAutoEnvType((autoEnvObjTy as ClassType).getOrThrow())
        }
        let parent = user.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion auto-env cast user has no parent block")
        let unbox = builder.CreateUnBoxToValue(unboxRetTy, autoEnvObj, parent)
        unbox.MoveBefore(user)
        return RequireResult(unbox)
    }

    private func GetFuncTypeWithoutThisPtrFromAutoEnvType(autoEnvType: ClassType): FuncType {
        CJC_ASSERT(autoEnvType.IsAutoEnv())
        if (autoEnvType.IsAutoEnvBase()) {
            return GetClosureCallType(autoEnvType, builder)
        }
        let parent = autoEnvType.GetSuperClassTy(builder: builder).getOrThrow()
        return GetFuncTypeWithoutThisPtrFromAutoEnvType(ClosureClassView(parent, autoEnvType))
    }

    private func BoxAllMutableVars(rawEnvs: ArrayList<Value>): ArrayList<Value> {
        let boxedEnvs = ArrayList<Value>()
        for (env in rawEnvs) {
            if (IsMutableVarType(env)) {
                if (let Some(local) <- env.AsLocalVar()) {
                    boxedEnvs.add(BoxMutableVar(local))
                } else {
                    boxedEnvs.add(env)
                }
            } else {
                boxedEnvs.add(env)
            }
        }
        return boxedEnvs
    }

    private func CreateBoxClassObj(env: LocalVar, classDef: ClassDef): LocalVar {
        let envExpr = env.GetExpr() ??
            throw IllegalStateException("ClosureConversion mutable capture has no defining expression")
        let parent = envExpr.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion mutable capture has no parent block")
        // The box must live in the same region as the variable it holds, or the runtime write barrier
        // rejects it ("heap object must not reference local object"). Gate on IsLocalRegion() to match
        // SetMemRegion, which opens no region for a modal but Copyable capture (`Int64 @local?`).
        // Official !2370 f463f5a8, ClosureConversion.cpp:1131-1143 @63bf237b.
        let envTy = env.GetType() ??
            throw IllegalStateException("ClosureConversion mutable capture has no type")
        let capturedTy = envTy.StripAllRefs()
        let boxModal = if (capturedTy.IsLocalRegion()) { capturedTy.GetModalInfo() } else { ModalInfo() }
        let classTy = builder.WithModal(RequireClassType(classDef), boxModal)
        let obj = builder.CreateAllocate(builder.context.GetRefTy(classTy), classTy, parent)
        obj.SetDebugLocation(envExpr.GetDebugLocation())
        obj.MoveBefore(envExpr)
        return RequireResult(obj)
    }

    private func ReplaceEnvWithBoxObjMemberVar(env: LocalVar, boxObj: LocalVar, lValue: LocalVar): Unit {
        let debugExpr = env.GetDebugExpr()
        for (user in env.GetUsers()) {
            let userParent = user.GetParentBlock() ??
                throw IllegalStateException("ClosureConversion mutable capture user has no parent block")
            let path = ArrayList<UInt64>([0u64])
            if (let Some(store) <- (user as Store)) {
                let storeField = builder.CreateStoreElementRef(store.GetValue(), boxObj, path, userParent)
                storeField.MoveBefore(user)
                user.RemoveSelfFromBlock()
                continue
            }
            let fieldRef = builder.CreateGetElementRef(env.GetType() ??
                throw IllegalStateException("ClosureConversion mutable capture has no type"), boxObj, path, userParent)
            fieldRef.MoveBefore(user)
            user.ReplaceOperand(env, RequireResult(fieldRef))
        }
        if (let Some(oldDebug) <- debugExpr) {
            let parent = oldDebug.GetParentBlock() ??
                throw IllegalStateException("ClosureConversion mutable capture debug has no parent block")
            let newDebug = builder.CreateDebug(builder.context.GetUnitTy(), lValue,
                oldDebug.GetSrcCodeIdentifier(), parent)
            newDebug.SetDebugLocation(oldDebug.GetDebugLocation())
            newDebug.MoveBefore(oldDebug)
            oldDebug.RemoveSelfFromBlock()
        }
        if (opts.chirDebugOptimizer) {
            PrintMutableVarInfo(env.GetExpr().getOrThrow().GetDebugLocation().GetBeginPos())
        }
        if (!PreserveCapturedReturnValue(env, boxObj)) {
            env.GetExpr().getOrThrow().RemoveSelfFromBlock()
        }
    }

    private func PreserveCapturedReturnValue(env: LocalVar, boxObj: LocalVar): Bool {
        if (!env.IsRetValue()) {
            return false
        }
        // EXIT reads the function/lambda return slot implicitly, so that read is
        // absent from env.GetUsers(). A constructor's captured `this` can be this
        // very slot. Keep its allocation and copy the current boxed value back
        // on every normal exit; exceptions must not acquire a return edge.
        let body = env.GetExpr().getOrThrow().GetParentBlockGroup().getOrThrow()
        CJC_ASSERT(GetReturnValue(body).getOrThrow().nodeId == env.nodeId)
        let slotTy = env.GetType().getOrThrow()
        let valueTy = (slotTy as RefType).getOrThrow().GetBaseType()
        for (block in body.GetBlocks()) {
            if (let Some(exit) <- block.GetTerminator()) {
                if (exit.GetExprKind() != ExprKind.EXIT) {
                    continue
                }
                let field = builder.CreateGetElementRef(slotTy, boxObj, ArrayList<UInt64>([0u64]), block)
                let current = builder.CreateLoad(valueTy, RequireResult(field), block)
                let result = builder.CreateStore(RequireResult(current), env, block)
                for (expr in ArrayList<Expression>([field, current, result])) {
                    expr.SetDebugLocation(exit.GetDebugLocation())
                    expr.MoveBefore(exit)
                }
            }
        }
        return true
    }

    private func SetBoxClassAsMutableVar(rValue: LocalVar, srcCodeIdentifier: String): (LocalVar, LocalVar) {
        let parent = rValue.GetExpr().getOrThrow().GetParentBlock().getOrThrow()
        let retTy = builder.context.GetRefTy(rValue.GetType().getOrThrow())
        let lValueExpr = builder.CreateAllocate(retTy, rValue.GetType().getOrThrow(), parent)
        let lValue = RequireResult(lValueExpr)
        lValue.SetSrcCodeIdentifier(srcCodeIdentifier)
        lValueExpr.MoveAfter(rValue.GetExpr().getOrThrow())
        let assignment = builder.CreateStore(rValue, lValue, parent)
        assignment.MoveAfter(lValueExpr)
        let load = builder.CreateLoad(rValue.GetType().getOrThrow(), lValue, parent)
        load.MoveAfter(assignment)
        return (lValue, RequireResult(load))
    }

    private func BoxMutableVar(env: LocalVar): Value {
        let rawEnvTy = env.GetType() ??
            throw IllegalStateException("ClosureConversion mutable capture has no type")
        let envTy = (rawEnvTy as RefType) ??
            throw IllegalStateException("ClosureConversion mutable capture is not a ref")
        let classDef = CreateBoxClassDef(envTy.GetBaseType())
        var boxObj = CreateBoxClassObj(env, classDef)
        var allocRes = boxObj
        if (opts.enableCompileDebug) {
            let (lValue, rValue) = SetBoxClassAsMutableVar(boxObj, env.GetSrcCodeIdentifier())
            allocRes = lValue
            boxObj = rValue
        }
        ReplaceEnvWithBoxObjMemberVar(env, boxObj, allocRes)
        return boxObj
    }

    private func CreateBoxClassDef(valueTy: Type): ClassDef {
        if (let Some(found) <- boxClassMap.get(valueTy)) {
            return found
        }
        let className = CC_CAPTURED_PREFIX + valueTy.ToString()
        let classDef = builder.CreateClassDef(CurrentPackage().GetName(), className)
        SetObjectSuperClass(classDef)
        let genericTypes = ArrayList<GenericType>()
        CollectGenericTypes(valueTy, genericTypes)
        let typeArgs = ArrayList<Type>()
        for (genericTy in genericTypes) {
            classDef.AddGenericTypeParam(genericTy)
            typeArgs.add(genericTy)
        }
        let classTy = builder.context.GetClassTy(classDef, typeArgs)
        classDef.SetType(classTy)
        classDef.Set<IsCapturedClassInCC, Bool>(true)
        classDef.EnableAttr(Attribute.COMPILER_ADD)
        classDef.EnableAttr(Attribute.NO_REFLECT_INFO)
        if (!genericTypes.isEmpty()) {
            classDef.EnableAttr(Attribute.GENERIC)
        }
        let memberInfo = MemberVarInfo("value", valueTy, isStatic: false, isReadOnly: false, rawMangledName: "value")
        memberInfo.attributeInfo.Enable(Attribute.PUBLIC)
        classDef.AddInstanceVar(memberInfo)
        AddClassToPackage(classDef)
        boxClassMap[valueTy] = classDef
        return classDef
    }

    private func ConvertApplyToInvoke(apply: Apply, instParentType: ClassType, local: CHIRBuilder): Unit {
        let callee = apply.GetCallee()
        let methods = instParentType.GetClassDef().GetMethods()
        CJC_ASSERT(methods.size == 1)
        let funcContext = FuncCallContext(args: apply.GetArgs(), thisType: Some(instParentType))
        let invokeContext = InvokeCallContext(methods[0], callee, funcContext)
        let retTy = apply.GetResultType() ??
            throw IllegalStateException("ClosureConversion apply has no result type")
        let parent = apply.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion apply has no parent block")
        let invoke = local.CreateInvoke(retTy, invokeContext, parent)
        invoke.SetDebugLocation(apply.GetDebugLocation())
        invoke.SetVirtualMethodOffset(0u64)
        apply.ReplaceWith(invoke)
    }

    private func ConvertTryApplyToTryInvoke(apply: TryApply, instParentType: ClassType, local: CHIRBuilder): Unit {
        let callee = apply.GetCallee()
        let methods = instParentType.GetClassDef().GetMethods()
        CJC_ASSERT(methods.size == 1)
        let funcContext = FuncCallContext(args: apply.GetArgs(), thisType: Some(instParentType))
        let invokeContext = InvokeCallContext(methods[0], callee, funcContext)
        let retTy = apply.GetResultType() ??
            throw IllegalStateException("ClosureConversion apply-with-exception has no result type")
        let invoke = local.CreateTryInvoke(retTy, invokeContext, apply.GetSuccessBlock(),
            apply.GetErrorBlock(), apply.GetParentBlock() ??
                throw IllegalStateException("ClosureConversion apply-with-exception has no parent block"))
        invoke.SetDebugLocation(apply.GetDebugLocation())
        invoke.SetVirtualMethodOffset(0u64)
        apply.ReplaceWith(invoke)
    }

    private func ResolveAutoEnvCallParentType(callee: Value, call: Expression): ClassType {
        if (let Some(calleeTy) <- callee.GetType()) {
            if (let Some(funcTy) <- (calleeTy as FuncType)) {
                let baseDef = GetOrCreateAutoEnvBaseDef(funcTy)
                let instParentType = InstantiateAutoEnvBaseType(baseDef, funcTy)
                return ClosureClassView(InstantiateAutoEnvGenericBaseType(instParentType, call), funcTy)
            }
            if (let Some(refTy) <- (calleeTy as RefType)) {
                if (let Some(classTy) <- (refTy.GetBaseType() as ClassType)) {
                    return classTy
                }
            }
        }
        let _ = call
        throw IllegalStateException("not yet handled in ClosureConversion: applying non-AutoEnv callee")
    }

    private func GetAutoEnvGenericBase(closureType: ClassType): ClassType {
        if (closureType.IsAutoEnvGenericBase()) {
            return closureType
        }
        return GetAutoEnvGenericBase(closureType.GetSuperClassTy(builder: builder).getOrThrow())
    }

    private func InstantiateAutoEnvGenericBaseType(closureType: ClassType, expr: Expression): ClassType {
        if (!closureType.IsGenericRelated()) {
            return closureType
        }
        let funcTypeArgs = ArrayList<Type>()
        if (let Some(apply) <- (expr as Apply)) {
            for (arg in apply.GetArgs()) {
                funcTypeArgs.add(arg.GetType().getOrThrow())
            }
        } else if (let Some(applyE) <- (expr as TryApply)) {
            for (arg in applyE.GetArgs()) {
                funcTypeArgs.add(arg.GetType().getOrThrow())
            }
        } else {
            return closureType
        }
        funcTypeArgs.add(expr.GetResultType().getOrThrow())
        let autoEnvGenericBase = GetAutoEnvGenericBase(closureType)
        let autoEnvTypeArgs = autoEnvGenericBase.GetGenericArgs()
        let replaceTable = HashMap<Int64, Type>()
        CJC_ASSERT(autoEnvTypeArgs.size == funcTypeArgs.size)
        var idx: Int64 = 0
        while (idx < funcTypeArgs.size) {
            if (autoEnvTypeArgs[idx].IsGeneric() && !funcTypeArgs[idx].IsGeneric()) {
                replaceTable[(autoEnvTypeArgs[idx] as GenericType).getOrThrow().objectId] = funcTypeArgs[idx]
            }
            idx++
        }
        return (ReplaceRawGenericArgType(closureType, replaceTable, builder) as ClassType).getOrThrow()
    }

    private func ApplyNeedConvertToInvoke(apply: Apply): Bool {
        if (apply.GetCallee().IsFunc()) {
            return false
        }
        if (let Some(calleeTy) <- apply.GetCallee().GetType()) {
            return calleeTy.IsCJFunc()
        }
        return false
    }

    private func TryApplyNeedConvertToTryInvoke(apply: TryApply): Bool {
        if (apply.GetCallee().IsFunc()) {
            return false
        }
        if (let Some(calleeTy) <- apply.GetCallee().GetType()) {
            return calleeTy.IsCJFunc()
        }
        return false
    }

    private func TypeCastNeedConvertToBox(expr: Expression): Bool {
        let typecast = (expr as ClassStaticCast) ?? return false
        let targetTy = typecast.GetTargetType() ??
            throw IllegalStateException("ClosureConversion TypeCast has no target type")
        let sourceTy = typecast.GetSourceType() ??
            throw IllegalStateException("ClosureConversion TypeCast has no source type")
        return targetTy.IsCJFunc() && !sourceTy.IsCJFunc()
    }

    private func TypeCastNeedConvertToUnBox(expr: Expression): Bool {
        let typecast = (expr as ClassStaticCast) ?? return false
        let sourceTy = typecast.GetSourceType() ??
            throw IllegalStateException("ClosureConversion TypeCast has no source type")
        let targetTy = typecast.GetTargetType() ??
            throw IllegalStateException("ClosureConversion TypeCast has no target type")
        return sourceTy.IsCJFunc() && !targetTy.IsCJFunc()
    }

    private func BoxNeedConvertToTypeCast(expr: Expression): Bool {
        let box = (expr as Box) ?? return false
        let sourceTy = box.GetSourceType() ??
            throw IllegalStateException("ClosureConversion Box has no source type")
        return sourceTy.IsCJFunc()
    }

    private func UnBoxNeedConvertToTypeCast(expr: Expression): Bool {
        let unbox = (expr as UnBoxToValue) ?? return false
        let targetTy = unbox.GetTargetType() ??
            throw IllegalStateException("ClosureConversion UnBoxToValue has no target type")
        return targetTy.IsCJFunc()
    }

    private func InstantiateAutoEnvBaseType(autoEnvBaseDef: ClassDef, funcTy: FuncType): ClassType {
        let args = ArrayList<Type>()
        if (!autoEnvBaseDef.GetGenericTypeParams().isEmpty()) {
            for (arg in funcTy.GetTypeArgs()) { args.add(builder.WithModal(arg, ModalInfo())) }
        }
        return builder.context.GetClassTy(autoEnvBaseDef, args)
    }

    private func OperandNeedTypeCast(args: ArrayList<Value>, paramTypes: ArrayList<Type>,
        offset: Int64): ArrayList<Int64> {
        let index = ArrayList<Int64>()
        CJC_ASSERT(args.size == paramTypes.size)
        var idx: Int64 = 0
        while (idx < paramTypes.size) {
            let paramTy = paramTypes[idx].StripAllRefs()
            let argTy = args[idx].GetType().getOrThrow().StripAllRefs()
            if (!paramTy.IsAutoEnvBase() || !argTy.IsAutoEnvBase()) {
                idx++
                continue
            }
            let paramTyDef = (paramTy as ClassType).getOrThrow().GetClassDef()
            let argTyDef = (argTy as ClassType).getOrThrow().GetClassDef()
            if (let Some(argSuperDef) <- argTyDef.GetSuperClassDef()) {
                if (refEq(argSuperDef, paramTyDef)) {
                    index.add(idx + offset)
                }
            }
            idx++
        }
        return index
    }

    private func GetFieldBaseType(base: Value): Option<Type> {
        if (!base.IsLocalVar()) {
            return base.GetType()
        }
        let expr = (base as LocalVar).getOrThrow().GetExpr() ?? return base.GetType()
        if (expr.GetExprKind() != ExprKind.CLASS_STATIC_CAST) {
            return base.GetType()
        }
        let srcValType = (expr as TypeCast).getOrThrow().GetSourceValue().GetType().getOrThrow()
        if (srcValType.IsEnum()) {
            return None
        }
        return base.GetType()
    }

    private func FieldRetValNeedWrapper(e: Field): Bool {
        let fieldRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!fieldRetType.IsAutoEnvInstBase()) {
            return false
        }
        var declaredType = GetFieldBaseType(e.GetBase())
        if (declaredType.isNone()) {
            return true
        }
        for (idx in e.GetPath()) {
            declaredType = GetFieldOfType(declaredType.getOrThrow(), idx, builder)
            CJC_ASSERT(declaredType.isSome())
        }
        return !declaredType.getOrThrow().StripAllRefs().IsAutoEnvInstBase()
    }

    private func IsAutoEnvGenericType(ty: Type): Bool {
        if (!ty.IsAutoEnv()) {
            return false
        }
        if (ty.IsAutoEnvGenericBase()) {
            return true
        }
        let classTy = (ty as ClassType).getOrThrow()
        let parentType = classTy.GetClassDef().GetSuperClassTy()
        return parentType.isSome() && parentType.getOrThrow().IsAutoEnvGenericBase() && !ty.IsAutoEnvInstBase()
    }

    private func EnumConstructorNeedTypeCast(e: Expression): (Bool, ArrayList<Int64>) {
        let index = ArrayList<Int64>()
        let tuple = (e as Tuple) ?? return (false, index)
        let resultType = tuple.GetResult().getOrThrow().GetType().getOrThrow()
        if (!resultType.IsEnum()) {
            return (false, index)
        }
        let enumDef = (resultType as EnumType).getOrThrow().GetEnumDef()
        let selectorExpr = ((tuple.GetOperand(0) as LocalVar).getOrThrow().GetExpr().getOrThrow() as Constant).
            getOrThrow()
        var ctorIndex: Int64 = 0
        if (selectorExpr.IsIntLit()) {
            ctorIndex = Int64(selectorExpr.GetUnsignedIntLitVal())
        } else if (selectorExpr.IsBoolLit()) {
            ctorIndex = if (selectorExpr.GetBoolLitVal()) { 1 } else { 0 }
        } else {
            throw IllegalStateException("ClosureConversion enum constructor selector is not int or bool")
        }
        let constructor = enumDef.GetCtor(ctorIndex)
        let paramTypes = constructor.funcType.getOrThrow().GetParamTypes()
        let args = tuple.GetOperands()
        args.remove(at: 0)
        let castIndex = OperandNeedTypeCast(args, paramTypes, 1)
        return (!castIndex.isEmpty(), castIndex)
    }

    private func TupleNeedTypeCast(e: Expression): (Bool, ArrayList<Int64>) {
        let index = ArrayList<Int64>()
        let tuple = (e as Tuple) ?? return (false, index)
        let resultType = tuple.GetResult().getOrThrow().GetType().getOrThrow()
        let tupleType = (resultType as TupleType) ?? return (false, index)
        let castIndex = OperandNeedTypeCast(tuple.GetOperands(), tupleType.GetElementTypes(), 0)
        return (!castIndex.isEmpty(), castIndex)
    }

    private func AddTypeCastForOperand(expr: Expression, index: ArrayList<Int64>): Unit {
        let parentBlock = expr.GetParentBlock() ??
            throw IllegalStateException("ClosureConversion typecast operand has no parent block")
        for (idx in index) {
            let op = expr.GetOperand(idx)
            let opClassTy = (op.GetType().getOrThrow().StripAllRefs() as ClassType).getOrThrow()
            let parent = opClassTy.GetSuperClassTy(builder: builder).getOrThrow()
            let expectedType = builder.context.GetRefTy(ClosureClassView(parent, opClassTy))
            let typecast = builder.CreateClassStaticCast(expectedType, op, parentBlock)
            typecast.MoveBefore(expr)
            expr.ReplaceOperand(idx, RequireResult(typecast))
        }
    }

    private func ReplaceOperandWithAutoEnvWrapperClass(op: Value, autoEnvWrapperClass: Value,
        skip: ArrayList<Expression>): Unit {
        for (user in op.GetUsers()) {
            var shouldSkip = user.GetExprKind() == ExprKind.INSTANCEOF
            if (!shouldSkip) {
                for (skipExpr in skip) {
                    if (refEq(skipExpr, user)) {
                        shouldSkip = true
                        break
                    }
                }
            }
            if (!shouldSkip) {
                user.ReplaceOperand(op, autoEnvWrapperClass)
            }
        }
    }

    private func GetFuncTypeFromAutoEnvBaseDef(autoEnvBaseDef: ClassDef): (String, FuncType) {
        let methods = autoEnvBaseDef.GetMethods()
        CJC_ASSERT(methods.size == 1)
        return (methods[0].GetSrcCodeIdentifier(), methods[0].GetFuncType().getOrThrow())
    }

    private func CreateAutoEnvWrapper(className: String, superClassType: ClassType): ClassDef {
        let wrapperClassDef = builder.CreateClassDef(CurrentPackage().GetName(), className, "")
        let classType = builder.context.GetClassTy(wrapperClassDef, ArrayList<Type>())
        wrapperClassDef.SetType(classType)
        wrapperClassDef.SetSuperClassTy(superClassType)
        SetAutoEnvImplDefAttr(wrapperClassDef)
        AddClassToPackage(wrapperClassDef)
        return wrapperClassDef
    }

    private func CreateMemberVarInAutoEnvWrapper(autoEnvWrapperDef: ClassDef): Unit {
        let memberVarBaseType = autoEnvWrapperDef.GetSuperClassTy().getOrThrow().GetSuperClassTy(builder: builder).
            getOrThrow()
        let memberVarType = builder.context.GetRefTy(memberVarBaseType)
        let memberVar = MemberVarInfo("v", memberVarType, isStatic: false, isReadOnly: false,
            rawMangledName: "v")
        memberVar.attributeInfo.Enable(Attribute.PUBLIC)
        autoEnvWrapperDef.AddInstanceVar(memberVar)
    }

    private func CreateGenericMethodInAutoEnvWrapper(autoEnvWrapperDef: ClassDef): Function {
        let memberVars = autoEnvWrapperDef.GetDirectInstanceVars()
        CJC_ASSERT(memberVars.size == 1)
        let memberVarType = (memberVars[0].ty.StripAllRefs() as ClassType).getOrThrow()
        let base = autoEnvWrapperDef.GetSuperClassTy().getOrThrow().GetSuperClassTy(builder: builder).getOrThrow()
        let instMap = HashMap<Int64, (GenericType, Type)>()
        base.GetInstMap(instMap, builder)
        let (_, signature) = GetFuncTypeFromAutoEnvBaseDef(base.GetClassDef())
        let args = ReplaceRawGenericArgType(signature, instMap, builder).GetTypeArgs()
        args.remove(at: 0)
        let (paramTypes, retType) = CreateFuncTypeWithBoxType(autoEnvWrapperDef, args,
            HashMap<String, Type>())
        paramTypes.add(builder.context.GetRefTy(RequireClassType(autoEnvWrapperDef)), at: 0)
        let funcType = builder.context.GetFuncTy(paramTypes, retType)
        let funcMangledName = GenerateWrapperClassGenericOverrideFuncMangleName(autoEnvWrapperDef)
        let fn = CreateCCFunction(funcType, funcMangledName, GENERIC_VIRTUAL_FUNC)
        autoEnvWrapperDef.AddMethod(fn)
        SetMemberMethodAttr(fn, false)

        let blockGroup = builder.CreateBlockGroup(fn)
        fn.InitBody(blockGroup)
        let entry = builder.CreateBlock(blockGroup)
        blockGroup.SetEntryBlock(entry)
        for (paramTy in paramTypes) {
            builder.CreateParameter(paramTy, INVALID_LOCATION, fn)
        }

        let createdAllocate2191 = builder.CreateAllocate(builder.context.GetRefTy(retType), retType, entry)
        entry.AppendExpression(createdAllocate2191)
        let retVal = RequireResult(createdAllocate2191)
        fn.SetReturnValue(retVal)

        let instCustomType = memberVarType
        let methods = instCustomType.GetClassDef().GetMethods()
        CJC_ASSERT(methods.size == 1)
        let funcParams = fn.GetParams()
        let invokeArgs = ArrayList<Value>()
        var idx: Int64 = 1
        while (idx < funcParams.size) {
            invokeArgs.add(funcParams[idx])
            idx++
        }

        let memberVarRefType = builder.context.GetRefTy(memberVarType)
        let memberVarRefRefType = builder.context.GetRefTy(memberVarRefType)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let createdGetElementRef2210 = builder.CreateGetElementRef(memberVarRefRefType, funcParams[0], path, entry)
        entry.AppendExpression(createdGetElementRef2210)
        let memberVarRefRef = RequireResult(createdGetElementRef2210)
        let createdLoad2211 = builder.CreateLoad(memberVarRefType, memberVarRefRef, entry)
        entry.AppendExpression(createdLoad2211)
        let memberVarRef = RequireResult(createdLoad2211)
        let invokeInfo = InvokeCallContext(methods[0], memberVarRef,
            FuncCallContext(args: invokeArgs, thisType: Some(instCustomType)))
        let invoke = builder.CreateInvoke(retType, invokeInfo, entry)
        entry.AppendExpression(invoke)
        invoke.SetVirtualMethodOffset(0u64)
        let createdStore2219 = builder.CreateStore(RequireResult(invoke), retVal, entry)
        entry.AppendExpression(createdStore2219)
        let createdExit2220 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit2220)
        return fn
    }

    private func CreateInstMethodInAutoEnvWrapper(autoEnvWrapperDef: ClassDef, genericFunc: Function): Unit {
        let superDef = autoEnvWrapperDef.GetSuperClassDef().getOrThrow()
        CJC_ASSERT(superDef.GetType().getOrThrow().IsAutoEnvInstBase())
        let methods = superDef.GetMethods()
        CJC_ASSERT(methods.size == 1)
        let parentFuncType = methods[0].GetFuncType().getOrThrow()
        let paramTypes = parentFuncType.GetParamTypes()
        CJC_ASSERT(!paramTypes.isEmpty())
        paramTypes[0] = builder.context.GetRefTy(RequireClassType(autoEnvWrapperDef))
        let retType = parentFuncType.GetReturnType()
        let funcType = builder.context.GetFuncTy(paramTypes, retType)
        let funcMangledName = GenerateWrapperClassInstOverrideFuncMangleName(autoEnvWrapperDef)
        let fn = CreateCCFunction(funcType, funcMangledName, INST_VIRTUAL_FUNC)
        autoEnvWrapperDef.AddMethod(fn)
        SetMemberMethodAttr(fn, false)

        let blockGroup = builder.CreateBlockGroup(fn)
        fn.InitBody(blockGroup)
        let entry = builder.CreateBlock(blockGroup)
        blockGroup.SetEntryBlock(entry)
        for (paramTy in paramTypes) {
            builder.CreateParameter(paramTy, INVALID_LOCATION, fn)
        }

        let createdAllocate2248 = builder.CreateAllocate(builder.context.GetRefTy(retType), retType, entry)
        entry.AppendExpression(createdAllocate2248)
        let retVal = RequireResult(createdAllocate2248)
        fn.SetReturnValue(retVal)
        let applyArgs = ArrayList<Value>()
        for (param in fn.GetParams()) {
            applyArgs.add(param)
        }
        let apply = builder.CreateApply(retType, genericFunc, FuncCallContext(args: applyArgs,
            thisType: Some(RequireClassType(autoEnvWrapperDef))), entry)
        entry.AppendExpression(apply)
        let createdStore2256 = builder.CreateStore(RequireResult(apply), retVal, entry)
        entry.AppendExpression(createdStore2256)
        let createdExit2257 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit2257)
        CastApplyArgAndRetIfNeed(apply)
    }

    private func GetOrCreateAutoEnvWrapper(instAutoEnvBaseType: ClassType): ClassDef {
        let instAutoEnvBaseDef = instAutoEnvBaseType.GetClassDef()
        let wrapperName = GenerateWrapperClassMangleName(instAutoEnvBaseDef)
        if (let Some(frozen) <- frozenWrappers) { return frozen[wrapperName] }
        if (let Some(found) <- instAutoEnvWrapperDefs.get(wrapperName)) {
            return found
        }
        // The cache is keyed by the definition; the first use must not color its superclass.
        let wrapperClassDef = CreateAutoEnvWrapper(wrapperName, RequireClassType(instAutoEnvBaseDef))
        CreateMemberVarInAutoEnvWrapper(wrapperClassDef)
        let genericFunc = CreateGenericMethodInAutoEnvWrapper(wrapperClassDef)
        CreateInstMethodInAutoEnvWrapper(wrapperClassDef, genericFunc)
        instAutoEnvWrapperDefs[wrapperName] = wrapperClassDef
        return wrapperClassDef
    }

    private func CastApplyArgAndRetIfNeed(e: Apply): Unit {
        let maybeCalleeType = e.GetCallee().GetType().getOrThrow() as FuncType
        if (maybeCalleeType.isNone()) {
            return
        }
        let calleeType = maybeCalleeType.getOrThrow()
        if (!calleeType.IsCJFunc()) {
            return
        }
        let index = OperandNeedTypeCast(e.GetArgs(), calleeType.GetParamTypes(), 1)
        if (!index.isEmpty()) {
            AddTypeCastForOperand(e, index)
        }
        let declaredRetType = calleeType.GetReturnType().StripAllRefs()
        let applyRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!declaredRetType.IsAutoEnvInstBase() && applyRetType.IsAutoEnvInstBase()) {
            WrapApplyRetVal(e)
        }
    }

    private func WrapApplyRetVal(apply: Apply): Unit {
        let applyRetVal = apply.GetResult().getOrThrow()
        let applyRetType = applyRetVal.GetType().getOrThrow()
        let applyRetTypeNoRef = (applyRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(applyRetTypeNoRef)
        let newApplyRetType = builder.context.GetRefTy(ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().
            GetSuperClassTy().getOrThrow(), applyRetTypeNoRef))
        applyRetVal.SetType(newApplyRetType)
        let parentBlock = apply.GetParentBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), applyRetTypeNoRef)
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        allocate.MoveAfter(apply)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(applyRetVal, RequireResult(allocate), path, parentBlock)
        storeMemberVar.MoveAfter(allocate)
        let typecast = builder.CreateClassStaticCast(applyRetType, RequireResult(allocate), parentBlock)
        typecast.MoveAfter(storeMemberVar)
        let skip = ArrayList<Expression>()
        skip.add(storeMemberVar)
        ReplaceOperandWithAutoEnvWrapperClass(applyRetVal, RequireResult(typecast), skip)
    }

    private func CastTryApplyArgAndRetIfNeed(e: TryApply): Unit {
        let maybeCalleeType = e.GetCallee().GetType().getOrThrow() as FuncType
        if (maybeCalleeType.isNone()) {
            return
        }
        let calleeType = maybeCalleeType.getOrThrow()
        if (!calleeType.IsCJFunc()) {
            return
        }
        let index = OperandNeedTypeCast(e.GetArgs(), calleeType.GetParamTypes(), 1)
        if (!index.isEmpty()) {
            AddTypeCastForOperand(e, index)
        }
        let declaredRetType = calleeType.GetReturnType().StripAllRefs()
        let applyRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!declaredRetType.IsAutoEnvInstBase() && applyRetType.IsAutoEnvInstBase()) {
            WrapTryApplyRetVal(e)
        }
    }

    private func WrapTryApplyRetVal(apply: TryApply): Unit {
        let applyRetVal = apply.GetResult().getOrThrow()
        let applyRetType = applyRetVal.GetType().getOrThrow()
        let applyRetTypeNoRef = (applyRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(applyRetTypeNoRef)
        let newApplyRetType = builder.context.GetRefTy(ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().
            GetSuperClassTy().getOrThrow(), applyRetTypeNoRef))
        applyRetVal.SetType(newApplyRetType)
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), applyRetTypeNoRef)
        let autoEnvWrapperRefType = builder.context.GetRefTy(autoEnvWrapperType)
        for (user in applyRetVal.GetUsers()) {
            if (user.GetExprKind() == ExprKind.INSTANCEOF) {
                continue
            }
            let userParentBlock = user.GetParentBlock().getOrThrow()
            let allocate = builder.CreateAllocate(autoEnvWrapperRefType, autoEnvWrapperType, userParentBlock)
            allocate.MoveBefore(user)
            let path = ArrayList<UInt64>()
            path.add(0u64)
            let storeMemberVar = builder.CreateStoreElementRef(applyRetVal, RequireResult(allocate), path,
                userParentBlock)
            storeMemberVar.MoveAfter(allocate)
            let typecast = builder.CreateClassStaticCast(applyRetType, RequireResult(allocate), userParentBlock)
            typecast.MoveAfter(storeMemberVar)
            user.ReplaceOperand(applyRetVal, RequireResult(typecast))
        }
    }

    private func CastInvokeRetIfNeed(e: DynamicDispatch): Unit {
        let declaredRetType = e.GetMethodType().GetReturnType().StripAllRefs()
        let invokeRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!declaredRetType.IsAutoEnvInstBase() && invokeRetType.IsAutoEnvInstBase()) {
            WrapInvokeRetVal(e)
        }
    }

    private func WrapInvokeRetVal(e: DynamicDispatch): Unit {
        let invokeRetVal = e.GetResult().getOrThrow()
        let invokeRetType = invokeRetVal.GetType().getOrThrow()
        let invokeRetTypeNoRef = (invokeRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(invokeRetTypeNoRef)
        let newInvokeRetType = builder.context.GetRefTy(ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().
            GetSuperClassTy().getOrThrow(), invokeRetTypeNoRef))
        invokeRetVal.SetType(newInvokeRetType)
        let parentBlock = e.GetParentBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), invokeRetTypeNoRef)
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        allocate.MoveAfter(e)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(invokeRetVal, RequireResult(allocate), path, parentBlock)
        storeMemberVar.MoveAfter(allocate)
        let typecast = builder.CreateClassStaticCast(invokeRetType, RequireResult(allocate), parentBlock)
        typecast.MoveAfter(storeMemberVar)
        let skip = ArrayList<Expression>()
        skip.add(storeMemberVar)
        ReplaceOperandWithAutoEnvWrapperClass(invokeRetVal, RequireResult(typecast), skip)
    }

    private func CastTryInvokeRetIfNeed(e: DynamicDispatchWithException): Unit {
        let declaredRetType = e.GetMethodType().GetReturnType().StripAllRefs()
        let invokeRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!declaredRetType.IsAutoEnvInstBase() && invokeRetType.IsAutoEnvInstBase()) {
            WrapTryInvokeRetVal(e)
        }
    }

    private func WrapTryInvokeRetVal(e: DynamicDispatchWithException): Unit {
        let invokeRetVal = e.GetResult().getOrThrow()
        let invokeRetType = invokeRetVal.GetType().getOrThrow()
        let invokeRetTypeNoRef = (invokeRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(invokeRetTypeNoRef)
        let newInvokeRetType = builder.context.GetRefTy(ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().
            GetSuperClassTy().getOrThrow(), invokeRetTypeNoRef))
        invokeRetVal.SetType(newInvokeRetType)
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), invokeRetTypeNoRef)
        let autoEnvWrapperRefType = builder.context.GetRefTy(autoEnvWrapperType)
        for (user in invokeRetVal.GetUsers()) {
            if (user.GetExprKind() == ExprKind.INSTANCEOF) {
                continue
            }
            let userParentBlock = user.GetParentBlock().getOrThrow()
            let allocate = builder.CreateAllocate(autoEnvWrapperRefType, autoEnvWrapperType, userParentBlock)
            allocate.MoveBefore(user)
            let path = ArrayList<UInt64>()
            path.add(0u64)
            let storeMemberVar = builder.CreateStoreElementRef(invokeRetVal, RequireResult(allocate), path,
                userParentBlock)
            storeMemberVar.MoveAfter(allocate)
            let typecast = builder.CreateClassStaticCast(invokeRetType, RequireResult(allocate), userParentBlock)
            typecast.MoveAfter(storeMemberVar)
            user.ReplaceOperand(invokeRetVal, RequireResult(typecast))
        }
    }

    private func CastGetElementRefRetIfNeed(e: GetElementRef): Unit {
        let getEleRefRetType = e.GetResult().getOrThrow().GetType().getOrThrow().StripAllRefs()
        if (!getEleRefRetType.IsAutoEnvInstBase()) {
            return
        }
        var locationType = e.GetLocation().GetType().getOrThrow()
        for (idx in e.GetPath()) {
            locationType = GetFieldOfType(locationType, idx, builder).getOrThrow()
        }
        if (!locationType.StripAllRefs().IsAutoEnvInstBase()) {
            WrapGetElementRefRetVal(e)
        }
    }

    private func WrapGetElementRefRetVal(getEleRef: GetElementRef): Unit {
        let getEleRefRetVal = getEleRef.GetResult().getOrThrow()
        let getEleRefRetType = getEleRefRetVal.GetType().getOrThrow()
        CJC_ASSERT(getEleRefRetType.IsReferenceTypeWithRefDims(2))
        let getEleRefRetTypeNoRef = (getEleRefRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(getEleRefRetTypeNoRef)
        let newGetEleRefRetType = builder.context.GetRefTy(builder.context.GetRefTy(
            ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().GetSuperClassTy().getOrThrow(), getEleRefRetTypeNoRef)))
        getEleRefRetVal.SetType(newGetEleRefRetType)
        let parentBlock = getEleRef.GetParentBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), getEleRefRetTypeNoRef)
        let allocate1 = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        allocate1.MoveAfter(getEleRef)
        let loadRetType = (newGetEleRefRetType as RefType).getOrThrow().GetBaseType()
        let load = builder.CreateLoad(loadRetType, getEleRefRetVal, parentBlock)
        load.MoveAfter(allocate1)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(RequireResult(load), RequireResult(allocate1), path,
            parentBlock)
        storeMemberVar.MoveAfter(load)
        let expectedType = (getEleRefRetType as RefType).getOrThrow().GetBaseType()
        let typecast = builder.CreateClassStaticCast(expectedType, RequireResult(allocate1), parentBlock)
        typecast.MoveAfter(storeMemberVar)
        let typecastRetType = RequireResult(typecast).GetType().getOrThrow()
        let allocate2 = builder.CreateAllocate(builder.context.GetRefTy(typecastRetType), typecastRetType,
            parentBlock)
        allocate2.MoveAfter(typecast)
        let store = builder.CreateStore(RequireResult(typecast), RequireResult(allocate2), parentBlock)
        store.MoveAfter(allocate2)
        let skip = ArrayList<Expression>()
        skip.add(load)
        ReplaceOperandWithAutoEnvWrapperClass(getEleRefRetVal, RequireResult(allocate2), skip)
    }

    private func WrapFieldRetVal(field: Field): Unit {
        let fieldRetVal = field.GetResult().getOrThrow()
        let fieldRetType = fieldRetVal.GetType().getOrThrow()
        CJC_ASSERT(fieldRetType.IsReferenceTypeWithRefDims(1))
        let fieldRetTypeNoRef = (fieldRetType.StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(fieldRetTypeNoRef)
        let newFieldRetType = builder.context.GetRefTy(ClosureClassView(autoEnvWrapperDef.GetSuperClassDef().getOrThrow().
            GetSuperClassTy().getOrThrow(), fieldRetTypeNoRef))
        fieldRetVal.SetType(newFieldRetType)
        let parentBlock = field.GetParentBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), fieldRetTypeNoRef)
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        allocate.MoveAfter(field)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(fieldRetVal, RequireResult(allocate), path, parentBlock)
        storeMemberVar.MoveAfter(allocate)
        let typecast = builder.CreateClassStaticCast(fieldRetType, RequireResult(allocate), parentBlock)
        typecast.MoveAfter(storeMemberVar)
        let skip = ArrayList<Expression>()
        skip.add(storeMemberVar)
        ReplaceOperandWithAutoEnvWrapperClass(fieldRetVal, RequireResult(typecast), skip)
    }

    private func CastRawArrayInitByValueArgIfNeed(e: RawArrayInitByValue): Unit {
        let rawArrayType = (e.GetRawArray().GetType().getOrThrow().StripAllRefs() as RawArrayType).getOrThrow()
        let expectedType = ArrayList<Type>()
        expectedType.add(rawArrayType.GetElementType())
        let initValue = ArrayList<Value>()
        initValue.add(e.GetInitValue())
        let index = OperandNeedTypeCast(initValue, expectedType, 2)
        if (!index.isEmpty()) {
            AddTypeCastForOperand(e, index)
        }
    }

    private func CastTypeCastArgIfNeed(e: ClassStaticCast): Unit {
        let srcType = e.GetSourceType().getOrThrow().StripAllRefs()
        let targetType = e.GetTargetType().getOrThrow().StripAllRefs()
        if (IsAutoEnvGenericType(srcType) && targetType.IsAutoEnvInstBase()) {
            WrapTypeCastSrcVal(e)
        }
    }

    private func WrapTypeCastSrcVal(typecast: ClassStaticCast): Unit {
        let targetTypeNoRef = (typecast.GetTargetType().getOrThrow().StripAllRefs() as ClassType).getOrThrow()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper(targetTypeNoRef)
        let parentBlock = typecast.GetParentBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), typecast.GetSourceType().getOrThrow())
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        allocate.MoveBefore(typecast)
        let srcVal = typecast.GetSourceValue()
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(srcVal, RequireResult(allocate), path, parentBlock)
        storeMemberVar.MoveAfter(allocate)
        typecast.ReplaceOperand(srcVal, RequireResult(allocate))
    }

    private func CastSpawnArgIfNeed(e: SpawnBase): Unit {
        if (!e.IsExecuteClosure()) {
            return
        }
        let funcType = e.GetExecuteClosure().getOrThrow().GetFuncType().getOrThrow()
        let index = OperandNeedTypeCast(e.GetOperands(), funcType.GetParamTypes(), 0)
        if (!index.isEmpty()) {
            AddTypeCastForOperand(e, index)
        }
    }

    private func ModifyTypeMismatchInExpr(): Unit {
        let funcs = CurrentPackage().GetGlobalFuncsWithBody()
        let batches = CollectExpressions(funcs, { expr =>
            if (!(expr is Apply || expr is TryApply || expr is Invoke || expr is TryInvoke || expr is Tuple ||
                expr is GetElementRef || expr is Field || expr is RawArrayInitByValue ||
                expr is ClassStaticCast || expr is SpawnBase)) { return false }
            if ((let Some(ty) <- expr.GetResultType()) && ty.StripAllRefs().IsAutoEnvInstBase()) { return true }
            for (op in expr.GetOperandsRef()) {
                if ((let Some(ty) <- op.GetType()) && ty.StripAllRefs().IsAutoEnvBase()) { return true }
            }
            false
        })
        let ready = ArrayList<Function>()
        let byOwner = HashMap<Int64, ArrayList<Expression>>()
        let flush = { =>
            let _ = ParallelForFuncs<Unit>(ready, builder, PassJobs(), { fn, local =>
                let worker = ClosureConversion(local, opts: opts)
                worker.frozenWrappers = Some(instAutoEnvWrapperDefs)
                for (expr in byOwner[fn.nodeId]) { worker.ModifyTypeMismatch(expr) }
            }, orderGlobalUsers: true)
            ready.clear()
        }
        for (i in 0..funcs.size) {
            let batch = batches[i]
            if (batch.isEmpty()) { continue }
            var mayCreateWrapper = false
            for (expr in batch) {
                if (let Some(ret) <- expr.GetResultType()) {
                    let ty = ret.StripAllRefs()
                    if (ty.IsAutoEnvInstBase() && !instAutoEnvWrapperDefs.contains(
                        GenerateWrapperClassMangleName((ty as ClassType).getOrThrow().GetClassDef()))) {
                        mayCreateWrapper = true
                        break
                    }
                }
            }
            if (mayCreateWrapper) {
                flush()
                for (expr in batch) { ModifyTypeMismatch(expr) }
            } else {
                ready.add(funcs[i])
                byOwner[funcs[i].nodeId] = batch
            }
        }
        flush()
    }

    private func ModifyTypeMismatch(expr: Expression): Unit {
        if (let Some(apply) <- (expr as Apply)) {
            CastApplyArgAndRetIfNeed(apply)
        } else if (let Some(tryApply) <- (expr as TryApply)) {
            CastTryApplyArgAndRetIfNeed(tryApply)
        } else if (let Some(invoke) <- (expr as Invoke)) {
            CastInvokeRetIfNeed(invoke)
        } else if (let Some(tryInvoke) <- (expr as TryInvoke)) {
            CastTryInvokeRetIfNeed(tryInvoke)
        } else {
            let enumRes = EnumConstructorNeedTypeCast(expr)
            if (enumRes[0]) {
                AddTypeCastForOperand(expr, enumRes[1])
            } else {
                let tupleRes = TupleNeedTypeCast(expr)
                if (tupleRes[0]) {
                    AddTypeCastForOperand(expr, tupleRes[1])
                } else if (let Some(getElementRef) <- (expr as GetElementRef)) {
                    CastGetElementRefRetIfNeed(getElementRef)
                } else if (let Some(field) <- (expr as Field)) {
                    if (FieldRetValNeedWrapper(field)) {
                        WrapFieldRetVal(field)
                    }
                } else if (let Some(rawArrayInitByValue) <- (expr as RawArrayInitByValue)) {
                    CastRawArrayInitByValueArgIfNeed(rawArrayInitByValue)
                } else if (let Some(typecast) <- (expr as ClassStaticCast)) {
                    CastTypeCastArgIfNeed(typecast)
                } else if (let Some(spawnExpr) <- (expr as SpawnBase)) {
                    CastSpawnArgIfNeed(spawnExpr)
                }
            }
        }
    }

    private func ModifyTypeMismatchInFunc(fn: Function, paramIndex: Int64): Unit {
        let param = fn.GetParam(paramIndex)
        let paramType = param.GetType().getOrThrow().StripAllRefs()
        let autoEnvWrapperDef = GetOrCreateAutoEnvWrapper((paramType as ClassType).getOrThrow())
        let parentBlock = fn.GetBody().getOrThrow().GetEntryBlock().getOrThrow()
        let autoEnvWrapperType = ClosureClassView(RequireClassType(autoEnvWrapperDef), paramType)
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(autoEnvWrapperType), autoEnvWrapperType,
            parentBlock)
        // A parameter has one wrapper shared by all its users. Keep it in the entry
        // prologue, inside this function's region if SetMemRegion opened one.
        var opening: Option<Expression> = None
        if (autoEnvWrapperType.IsLocalRegion()) {
            for (expr in parentBlock.GetExpressions()) {
                if (expr.GetExprKind() == ExprKind.END_REGION) { break }
                if (expr.GetExprKind() == ExprKind.START_REGION) { opening = expr; break }
            }
        }
        if (let Some(start) <- opening) { allocate.MoveAfter(start) }
        else { parentBlock.InsertExprIntoHead(allocate) }
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let storeMemberVar = builder.CreateStoreElementRef(param, RequireResult(allocate), path, parentBlock)
        storeMemberVar.MoveAfter(allocate)
        let typecast = builder.CreateClassStaticCast(param.GetType().getOrThrow(), RequireResult(allocate), parentBlock)
        typecast.MoveAfter(storeMemberVar)
        let skip = ArrayList<Expression>()
        skip.add(storeMemberVar)
        ReplaceOperandWithAutoEnvWrapperClass(param, RequireResult(typecast), skip)
    }

    private func ModifyTypeMismatchInVTable(): Unit {
        for (fn in CurrentPackage().GetGlobalFuncsWithBody()) {
            if (fn.TestAttr(Attribute.SKIP_ANALYSIS)) {
                continue
            }
            let rawFuncType = fn.GetOverrideSrcFuncType() ?? continue
            let rawParamTypes = rawFuncType.GetParamTypes()
            let paramTypes = fn.GetFuncType().getOrThrow().GetParamTypes()
            CJC_ASSERT(rawParamTypes.size == paramTypes.size)
            var idx: Int64 = 0
            while (idx < rawParamTypes.size) {
                if (rawParamTypes[idx].StripAllRefs().IsAutoEnvGenericBase() &&
                    paramTypes[idx].StripAllRefs().IsAutoEnvInstBase()) {
                    ModifyTypeMismatchInFunc(fn, idx)
                }
                idx++
            }
        }
    }

    private func CreateGenericTypeParamForAutoEnvImplDef(value: Value): ArrayList<GenericType> {
        let result = GetVisiableGenericTypes(value)
        if (NeedAddThisType(value)) {
            result.add(builder.context.GetGenericTy("This", GENERIC_THIS_SRC_NAME), at: 0)
        }
        return result
    }

    private func AddGenericParamsNoDup(target: ArrayList<GenericType>, values: ArrayList<GenericType>): Unit {
        for (value in values) {
            var found = false
            for (existing in target) {
                if (GenericTypeKey(existing) == GenericTypeKey(value)) {
                    found = true
                    break
                }
            }
            if (!found) {
                target.add(value)
            }
        }
    }

    private func SubstituteGenericTypes(ty: Type, genericMap: HashMap<String, Type>): Type {
        if (genericMap.isEmpty()) { return ty }
        if (let Some(genericTy) <- (ty as GenericType)) {
            if (let Some(mapped) <- genericMap.get(GenericTypeKey(genericTy))) {
                return builder.WithModal(mapped, genericTy.GetModalInfo())
            }
            return ty
        }
        return CreateNewTypeWithArgs(ty, SubstituteGenericTypeArgs(ty.GetTypeArgs(), genericMap), builder)
    }

    private func SubstituteGenericTypeArgs(args: ArrayList<Type>, genericMap: HashMap<String, Type>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (arg in args) { out.add(SubstituteGenericTypes(arg, genericMap)) }
        return out
    }

    private func CollectGenericTypes(ty: Type, out: ArrayList<GenericType>): Unit {
        if (let Some(genericTy) <- (ty as GenericType)) {
            AddGenericParamsNoDup(out, MakeGenericList(genericTy))
            return
        }
        for (arg in ty.GetTypeArgs()) {
            CollectGenericTypes(arg, out)
        }
    }

    private func MakeGenericList(genericTy: GenericType): ArrayList<GenericType> {
        let out = ArrayList<GenericType>()
        out.add(genericTy)
        return out
    }

    private func FuncTypeHasGenericT(fn: Function): Bool {
        let funcTy = fn.GetFuncType() ??
            throw IllegalStateException("ClosureConversion function has no type")
        let params = funcTy.GetParamTypes()
        if (fn.IsLambda() && !params.isEmpty()) {
            params.remove(at: 0)
        }
        for (paramTy in params) {
            if (paramTy.IsGenericRelated()) {
                return true
            }
        }
        return funcTy.GetReturnType().IsGenericRelated()
    }

    private func IsMutableVarType(value: Value): Bool {
        if (value.IsParameter()) {
            return false
        }
        if (let Some(valueTy) <- value.GetType()) {
            if (let Some(refTy) <- (valueTy as RefType)) {
                return !refTy.GetBaseType().IsClassOrArray()
            }
        }
        return false
    }

    private func IsCalleeOfApply(user: Expression, op: Value): Bool {
        if (let Some(apply) <- (user as Apply)) {
            return apply.GetCallee() == op
        }
        if (let Some(tryApply) <- (user as TryApply)) {
            return tryApply.GetCallee() == op
        }
        if (let Some(invoke) <- (user as DynamicDispatch)) {
            return invoke.GetCallee() == op
        }
        if (let Some(tryInvoke) <- (user as DynamicDispatchWithException)) {
            return tryInvoke.GetCallee() == op
        }
        return false
    }

    private func RecordDuplicateLambdaName(lambdaFunc: Lambda): Unit {
        let name = lambdaFunc.GetIdentifier()
        if (duplicateLambdaName.contains(name)) {
            duplicateLambdaName[name] = (duplicateLambdaName.get(name) ?? 0) + 1
        } else {
            duplicateLambdaName[name] = 0
        }
    }

    private func GenerateGlobalFuncIdentifier(lambda: Lambda): String {
        let count = duplicateLambdaName.get(lambda.GetIdentifier()) ?? 0
        if (count == 0) {
            return lambda.GetIdentifier()
        }
        return lambda.GetIdentifier() + "$" + count.toString()
    }

    private func CreateCCFunction(funcTy: FuncType, identifier: String, srcCodeIdentifier: String,
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()): Function {
        let fn = builder.CreateFunction(funcTy, identifier, srcCodeIdentifier: srcCodeIdentifier,
            rawMangledName: identifier, packageName: CurrentPackage().GetName(),
            genericTypeParams: genericTypeParams)
        return fn
    }

    private func SetLiftedLambdaAttr(fn: Function, lambda: Lambda): Unit {
        fn.EnableAttr(Attribute.COMPILER_ADD)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        fn.EnableAttr(Attribute.INTERNAL)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        fn.SetFuncKind(FuncKind.LAMBDA)
        if (!lambda.GetGenericTypeParams().isEmpty()) {
            fn.EnableAttr(Attribute.GENERIC)
        }
        if (lambda.IsCompileTimeValue()) {
            fn.EnableAttr(Attribute.CONST)
        }
        if (let Some(body) <- lambda.GetBody()) {
            if (body.TestAttr(Attribute.NO_INLINE)) {
                fn.EnableAttr(Attribute.NO_INLINE)
            }
        }
    }

    private func SetMemberMethodAttr(fn: Function, isConst: Bool): Unit {
        fn.EnableAttr(Attribute.COMPILER_ADD)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        fn.EnableAttr(Attribute.INTERNAL)
        fn.EnableAttr(Attribute.PUBLIC)
        fn.EnableAttr(Attribute.NO_DEBUG_INFO)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        if (isConst) {
            fn.EnableAttr(Attribute.CONST)
        }
    }

    private func SetObjectSuperClass(classDef: ClassDef): Unit {
        if (let Some(objectTy) <- builder.context.GetObjectTy()) {
            classDef.SetSuperClassTy(objectTy)
        }
    }

    private func MarkAutoEnvClass(classDef: ClassDef): Unit {
        // ClosureConversion.cpp:113 SetAutoEnvImplDefAttr: def.Set<IsAutoEnvClass>(true).
        classDef.Set<IsAutoEnvClass, Bool>(true)
    }

    private func SetAutoEnvImplDefAttr(classDef: ClassDef): Unit {
        classDef.EnableAttr(Attribute.COMPILER_ADD)
        classDef.EnableAttr(Attribute.NO_REFLECT_INFO)
        MarkAutoEnvClass(classDef)
        classDef.SetLinkTypeInfo(BasicLinkage.INTERNAL)
    }

    private func SetAutoEnvBaseDefAttr(classDef: ClassDef): Unit {
        SetAutoEnvImplDefAttr(classDef)
        classDef.EnableAttr(Attribute.ABSTRACT)
    }

    private func AddClassToPackage(classDef: ClassDef): Unit {
        if (CurrentPackage().TryGetClassDef(classDef.GetIdentifier()).isNone()) {
            CurrentPackage().AddClass(classDef)
        }
    }

    private func RequireResult(expr: Expression): LocalVar {
        return expr.GetResult() ?? throw IllegalStateException("ClosureConversion expression has no result")
    }

    private func RequireClassType(classDef: ClassDef): ClassType {
        let ty = classDef.GetType() ??
            throw IllegalStateException("ClosureConversion class has no type: " + classDef.GetIdentifier())
        return (ty as ClassType) ??
            throw IllegalStateException("ClosureConversion class has no class type: " + classDef.GetIdentifier())
    }

    private func GenericOverrideFuncName(srcFunc: Function): String {
        return ReplaceManglePrefixWith(srcFunc.GetIdentifierWithoutPrefix(), CC_FUNC_PREFIX) + "$g"
    }

    private func InstOverrideFuncName(srcFunc: Function): String {
        return ReplaceManglePrefixWith(srcFunc.GetIdentifierWithoutPrefix(), CC_FUNC_PREFIX) + "$i"
    }

    private func IsClosureConversionGeneratedFunction(fn: Function): Bool {
        return StripGlobalPrefix(fn.GetIdentifierWithoutPrefix()).startsWith(CC_FUNC_PREFIX)
    }

    private func ContainsFunction(functions: ArrayList<Function>, target: Function): Bool {
        for (fn in functions) {
            if (fn.nodeId == target.nodeId) {
                return true
            }
        }
        return false
    }

    private func AddFunctionNoDup(functions: ArrayList<Function>, target: Function): Unit {
        if (!ContainsFunction(functions, target)) {
            functions.add(target)
        }
    }

    private func ContainsClassDef(classes: ArrayList<ClassDef>, target: ClassDef): Bool {
        for (classDef in classes) {
            if (classDef.nodeId == target.nodeId) {
                return true
            }
        }
        return false
    }

    private func AddClassNoDup(classes: ArrayList<ClassDef>, target: ClassDef): Unit {
        if (!ContainsClassDef(classes, target)) {
            classes.add(target)
        }
    }

    private func StripGlobalPrefix(identifier: String): String {
        if (identifier.startsWith("@")) {
            return identifier[1..]
        }
        return identifier
    }

    private func ReplaceManglePrefixWith(identifier: String, newPrefix: String): String {
        if (identifier.startsWith(MANGLE_CANGJIE_PREFIX)) {
            return newPrefix + identifier[MANGLE_CANGJIE_PREFIX.size..]
        }
        throw IllegalArgumentException("Mangle name has no _C prefix to be replaced: " + identifier)
    }

    private func GenericTypeKey(ty: GenericType): String {
        return ty.GetIdentifier() + "#" + ty.GetSrcCodeIdentifier()
    }
}

// Read-only walk used by ClosureConversion.CollectNestedFunctions (runs twice per
// package, over every global function body).  Lambda bodies are visited before the
// lambda itself is recorded, exactly like the previous implementation.  It iterates
// the live block / expression / sub-group lists instead of the defensive snapshot
// copies returned by GetBlocks() / GetExpressions() / GetBlockGroups(); the walk
// never mutates the IR, so the visit order and the collected list are identical
// while the per-block ArrayList clones disappear.
func CollectNestedLambdasNoCopy(group: BlockGroup, nestedFuncs: ArrayList<Lambda>): Unit {
    for (block in group.GetBlocksRef()) {
        for (expr in block.GetExpressionsRef()) {
            if (let Some(lambdaExpr) <- (expr as Lambda)) {
                if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                    CollectNestedLambdasNoCopy(lambdaBody, nestedFuncs)
                }
                nestedFuncs.add(lambdaExpr)
            } else if (let Some(subGroups) <- expr.GetBlockGroupsRef()) {
                for (subGroup in subGroups) {
                    CollectNestedLambdasNoCopy(subGroup, nestedFuncs)
                }
            }
        }
    }
}
