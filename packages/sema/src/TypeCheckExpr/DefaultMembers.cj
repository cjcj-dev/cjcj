package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sync.AtomicInt64
import cjcj::ast.*
import cjcj::sema.NativeFFI.ArkTS.{ArkTSForeignClassLikeMember, IsArkTSPreparedInterface}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagArgument as BasicDiagArgument
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::sema.*
import cjcj::sema.Desugar.*
import cjcj::utils.CORE_PACKAGE_NAME as UTILS_CORE_PACKAGE_NAME
import cjcj::utils.{TaskQueue, TaskResult}
import cjcj::utils.OBJECT_NAME
import cjcj::utils.ProfileRecorder

private func CollectGenericParam(funcDecl: FuncDecl, desugared: FuncDecl): Unit {
    let funcBody = if (let Some(value) <- funcDecl.funcBody) { value } else { return }
    let originalGeneric = if (let Some(value) <- funcBody.generic) { value } else { return }
    if (originalGeneric.typeParameters.isEmpty()) {
        return
    }
    let generic = Generic()
    var typeParamIdx: Int64 = 0
    let orig2New = HashMap<String, String>()
    for (param in originalGeneric.typeParameters) {
        let typeParam = GenericParamDecl()
        let newIdentifier = param.identifier.Val() + "$" + typeParamIdx.toString()
        typeParamIdx++
        typeParam.identifier = SrcIdentifier(newIdentifier)
        typeParam.outerDecl = desugared
        if (!orig2New.contains(param.identifier.Val())) {
            orig2New[param.identifier.Val()] = newIdentifier
        }
        generic.typeParameters.add(typeParam)
    }
    for (constraint in originalGeneric.genericConstraints) {
        let genericConstraint = GenericConstraint()
        CopyBasicInfo(constraint, genericConstraint)
        let constraintType = constraint.refType.getOrThrow()
        let constraintIdentifier = constraintType.ref.identifier.Val()
        let newConstraintIdentifier = if (let Some(value) <- orig2New.get(constraintIdentifier)) {
            value
        } else {
            orig2New[constraintIdentifier] = ""
            ""
        }
        let refType = RefType()
        refType.ref.identifier = SrcIdentifier(newConstraintIdentifier)
        genericConstraint.refType = refType
        for (upperBound in constraint.upperBounds) {
            genericConstraint.upperBounds.add((ASTCloner.Clone(upperBound) as Type).getOrThrow())
        }
        generic.genericConstraints.add(genericConstraint)
    }
    desugared.funcBody.getOrThrow().generic = generic
    let replacesTypeParams = { node: Node =>
        if (let Some(refType) <- (node as RefType)) {
            if (let Some(newIdentifier) <- orig2New.get(refType.ref.identifier.Val())) {
                refType.ref.identifier = SrcIdentifier(newIdentifier)
            }
        } else if (let Some(refExpr) <- (node as RefExpr)) {
            if (let Some(newIdentifier) <- orig2New.get(refExpr.ref.identifier.Val())) {
                refExpr.ref.identifier = SrcIdentifier(newIdentifier)
            }
        }
        VisitAction.WALK_CHILDREN
    }
    let _ = Walker(desugared, visitPre: replacesTypeParams).Walk()
    desugared.EnableAttr(Attribute.GENERIC)
}

extend TypeChecker {
    internal func CheckPrimaryCtorBeforeMerge(root: Node): Unit {
        try (recorder = ProfileRecorder("PrepareTypeCheck", "CheckPrimaryCtorBeforeMerge")) {
            if (root.TestAttr(Attribute.TOOL_ADD)) {
                return
            }
            let walker = Walker(root, visitPre: { node: Node =>
                if (let Some(file) <- (node as File)) {
                    for (decl in file.decls) {
                        if (let Some(inheritableDecl) <- (decl as InheritableDecl)) {
                            if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL) {
                                CheckPrimaryCtorForClassOrStruct(inheritableDecl)
                            }
                        }
                    }
                    return VisitAction.SKIP_CHILDREN
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }

    private func CheckPrimaryCtorForClassOrStruct(inheritableDecl: InheritableDecl): Unit {
        if (inheritableDecl.TestAttr(Attribute.IMPORTED)) {
            return
        }
        var primaryCtor = false
        var hasDesugared = false
        var target: Option<PrimaryCtorDecl> = None
        for (decl in inheritableDecl.GetMemberDecls()) {
            if (let Some(primaryCtorDecl) <- (decl as PrimaryCtorDecl)) {
                if (primaryCtor) {
                    let typeName = if (inheritableDecl.astKind == ASTKind.CLASS_DECL) { "class" } else { "struct" }
                    Diagnose(impl.diag.getOrThrow(), primaryCtorDecl,
                        BasicDiagKind.sema_multiple_primary_constructors,
                        args: [BasicDiagArgument(typeName),
                            BasicDiagArgument(inheritableDecl.identifier.Val())]).Emit()
                } else {
                    primaryCtor = true
                    target = primaryCtorDecl
                }
                if (let Some(funcBody) <- primaryCtorDecl.funcBody) {
                    if (funcBody.generic.isSome()) {
                        Diagnose(impl.diag.getOrThrow(), decl, BasicDiagKind.sema_forbid_generic_constructor,
                            args: [BasicDiagArgument(decl.identifier.Val())]).Emit()
                    }
                    if (funcBody.paramLists.size > 1) {
                        Diagnose(impl.diag.getOrThrow(), funcBody.paramLists[0],
                            BasicDiagKind.sema_cannot_currying,
                            args: [BasicDiagArgument("constructor")]).Emit()
                    }
                }
            }
            if (decl.TestAttr(Attribute.PRIMARY_CONSTRUCTOR) && decl.astKind == ASTKind.FUNC_DECL) {
                hasDesugared = true
            }
        }
        if (let Some(primaryCtorDecl) <- target) {
            if (!hasDesugared) {
                DesugarPrimaryCtor(inheritableDecl, primaryCtorDecl)
            }
        }
    }

    internal func AddDefaultFunction(pkg: Package): Unit {
        if (pkg.TestAttr(Attribute.TOOL_ADD)) {
            return
        }
        for (file in pkg.files) {
            for (decl in file.decls) {
                AddDefaultFunctionForDecl(decl)
            }
        }
    }

    private func AddDefaultFunctionForDecl(decl: Decl): Unit {
        if (let Some(structDecl) <- (decl as StructDecl)) {
            if (let Some(body) <- structDecl.body) {
                if (body.TestAttr(Attribute.IS_BROKEN)) {
                    return
                }
                AddDefaultCtorIfNeeded(structDecl)
                AddSetterGetterInProp(structDecl)
                for (member in body.decls) {
                    AddDefaultFunctionForDecl(member)
                }
            }
            return
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            if (let Some(body) <- classDecl.body) {
                if (body.TestAttr(Attribute.IS_BROKEN)) {
                    return
                }
                AddDefaultCtorIfNeeded(classDecl)
                AddSetterGetterInProp(classDecl)
                AddDefaultSuperCallForConstructors(classDecl)
                for (member in body.decls) {
                    AddDefaultFunctionForDecl(member)
                }
            }
            return
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            if (let Some(body) <- interfaceDecl.body) {
                if (body.TestAttr(Attribute.IS_BROKEN)) {
                    return
                }
                AddSetterGetterInProp(interfaceDecl)
                for (member in body.decls) {
                    AddDefaultFunctionForDecl(member)
                }
            }
            return
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            AddSetterGetterInProp(enumDecl)
            for (member in enumDecl.members) {
                AddDefaultFunctionForDecl(member)
            }
            return
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            AddSetterGetterInProp(extendDecl)
            for (member in extendDecl.members) {
                AddDefaultFunctionForDecl(member)
            }
        }
    }

    internal func SetConstructorCalls(pkg: Package): Unit {
        let jobs = impl.ci.map({ ci =>
            if (ci.globalOptions.codegenDebugMode) { 1 } else { Int64(ci.globalOptions.GetJobs()) }
        }) ?? 1
        if (jobs <= 1 || pkg.files.size <= 4) {
            for (file in pkg.files) {
                for (decl in file.decls) {
                    SetConstructorCallsForDecl(decl)
                }
            }
            return
        }
        let capped = if (jobs > 16) { 16 } else { jobs }
        let width = if (pkg.files.size < capped) { pkg.files.size } else { capped }
        let nextFile = AtomicInt64(0)
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>(width)
        for (_ in 0..width) {
            results.add(queue.AddTask<Unit>({ =>
                while (true) {
                    let idx = nextFile.fetchAdd(1)
                    if (idx >= pkg.files.size) { break }
                    for (decl in pkg.files[idx].decls) {
                        SetConstructorCallsForDecl(decl)
                    }
                }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { result.get() }
    }

    private func SetConstructorCallsForDecl(decl: Decl): Unit {
        if (let Some(structDecl) <- (decl as StructDecl)) {
            if (let Some(body) <- structDecl.body) {
                for (member in body.decls) {
                    if (let Some(funcDecl) <- (member as FuncDecl)) {
                        if (IsInstanceConstructor(funcDecl)) {
                            SetFuncDeclConstructorCall(funcDecl)
                        }
                    }
                    SetConstructorCallsForDecl(member)
                }
            }
            return
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            if (let Some(body) <- classDecl.body) {
                for (member in body.decls) {
                    if (let Some(funcDecl) <- (member as FuncDecl)) {
                        if (IsInstanceConstructor(funcDecl)) {
                            SetFuncDeclConstructorCall(funcDecl)
                        }
                    }
                    SetConstructorCallsForDecl(member)
                }
            }
            return
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            if (let Some(body) <- interfaceDecl.body) {
                for (member in body.decls) {
                    SetConstructorCallsForDecl(member)
                }
            }
            return
        }
        if (let Some(enumDecl) <- (decl as EnumDecl)) {
            for (member in enumDecl.members) {
                SetConstructorCallsForDecl(member)
            }
            return
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            for (member in extendDecl.members) {
                SetConstructorCallsForDecl(member)
            }
        }
    }

    private func IsCoreObjectClass(classDecl: ClassDecl): Bool {
        var fullPackageName = ""
        if (let Some(fileValue) <- classDecl.curFile) {
            if (let Some(pkgValue) <- fileValue.curPackage) {
                fullPackageName = pkgValue.fullPackageName
            }
        }
        return classDecl.identifier.Val() == OBJECT_NAME && fullPackageName == UTILS_CORE_PACKAGE_NAME
    }

    private func AddDefaultSuperCallForConstructors(classDecl: ClassDecl): Unit {
        let classBody = if (let Some(bodyValue) <- classDecl.body) { bodyValue } else { return }
        for (member in classBody.decls) {
            if (let Some(funcDecl) <- (member as FuncDecl)) {
                if (!IsInstanceConstructor(funcDecl)) {
                    continue
                }
                if (let Some(funcBody) <- funcDecl.funcBody) {
                    if (let Some(_) <- funcBody.body) {
                        SetFuncDeclConstructorCall(funcDecl)
                        let noConstructorCall = match (funcDecl.constructorCall) {
                            case ConstructorCall.NONE => true
                            case _ => false
                        }
                        if (noConstructorCall && !IsCoreObjectClass(classDecl)) {
                            AddDefaultSuperCall(funcBody)
                            funcDecl.constructorCall = ConstructorCall.SUPER
                        }
                    }
                }
            }
        }
    }

    private func AddDefaultSuperCall(funcBody: FuncBody): Unit {
        let block = if (let Some(bodyValue) <- funcBody.body) { bodyValue } else { return }
        let hasSuper = Box<Bool>(false)
        let walker = Walker(block, visitPre: { node: Node =>
            if (let Some(refExpr) <- (node as RefExpr)) {
                if (refExpr.isSuper && refExpr.isBaseFunc) {
                    hasSuper.value = true
                    return VisitAction.STOP_NOW
                }
            } else if (node.astKind == ASTKind.FUNC_BODY) {
                return VisitAction.SKIP_CHILDREN
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        if (hasSuper.value) {
            return
        }
        let superCall = CallExpr()
        CopyBasicInfo(funcBody, superCall)
        let superExpr = CreateRefExpr("super")
        superExpr.isSuper = true
        superExpr.isAlone = false
        CopyBasicInfo(funcBody, superExpr)
        superCall.baseFunc = superExpr
        superCall.EnableAttr(Attribute.COMPILER_ADD)
        if (block.body.isEmpty()) {
            superCall.begin = funcBody.begin
        }
        RequirePrivateBodySyntax(block)
        block.body.add(superCall, at: 0)
    }

    private func SetFuncDeclConstructorCall(fd: FuncDecl): Unit {
        let funcBody = if (let Some(value) <- fd.funcBody) { value } else { return }
        let body = if (let Some(value) <- funcBody.body) { value } else { return }
        if (body.body.isEmpty()) {
            return
        }
        var refExpr: Option<RefExpr> = None
        if (let Some(callExpr) <- (body.body[0] as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                if (let Some(baseRef) <- (baseFunc as RefExpr)) {
                    refExpr = Some(baseRef)
                }
            }
        } else if (let Some(trailing) <- (body.body[0] as TrailingClosureExpr)) {
            if (let Some(desugar) <- trailing.desugarExpr) {
                if (let Some(callExpr) <- (desugar as CallExpr)) {
                    if (let Some(baseFunc) <- callExpr.baseFunc) {
                        if (let Some(baseRef) <- (baseFunc as RefExpr)) {
                            refExpr = Some(baseRef)
                        }
                    }
                } else if (let Some(baseRef) <- (desugar as RefExpr)) {
                    refExpr = Some(baseRef)
                }
            }
        }
        if (let Some(value) <- refExpr) {
            if (value.isThis && !fd.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) {
                fd.constructorCall = ConstructorCall.OTHER_INIT
            }
            if (value.isSuper) {
                fd.constructorCall = ConstructorCall.SUPER
            }
        }
    }

    internal func AddDefaultParamFunctions(pkg: Package): Unit {
        for (file in pkg.files) {
            for (decl in file.decls) {
                let walker = Walker(decl, visitPre: { node: Node =>
                    if (let Some(funcDecl) <- (node as FuncDecl)) {
                        GetSingleParamFunc(funcDecl)
                        if (funcDecl.IsFinalizer()) {
                            AddUnitType(funcDecl)
                        }
                        return VisitAction.WALK_CHILDREN
                    }
                    if (let Some(propDecl) <- (node as PropDecl)) {
                        AddReturnTypeForPropMemDecl(propDecl)
                        return VisitAction.WALK_CHILDREN
                    }
                    if (node.astKind == ASTKind.FUNC_PARAM) {
                        return VisitAction.SKIP_CHILDREN
                    }
                    VisitAction.WALK_CHILDREN
                })
                let _ = walker.Walk()
            }
        }
    }

    private func AddUnitType(fd: FuncDecl): Unit {
        let body = if (let Some(value) <- fd.funcBody) { value } else { return }
        if (let Some(_) <- body.retType) {
            return
        }
        let typeNode = PrimitiveType()
        typeNode.str = "Unit"
        typeNode.kind = TypeKind.TYPE_UNIT
        if (!body.paramLists.isEmpty()) {
            typeNode.begin = body.paramLists[0].end
            typeNode.end = body.paramLists[0].end
        }
        typeNode.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        typeNode.EnableAttr(Attribute.COMPILER_ADD)
        body.retType = Some(typeNode)
    }

    internal func AddReturnTypeForPropMemDecl(pd: PropDecl): Unit {
        for (getter in pd.getters) {
            let body = if (let Some(value) <- getter.funcBody) { value } else { continue }
            if (pd.typeNode.isSome() && body.retType.isNone()) {
                body.retType = ASTCloner.Clone(pd.typeNode.getOrThrow()) as Type
            }
        }
        for (setter in pd.setters) {
            let typeNode = if (let Some(value) <- pd.typeNode) { value } else { continue }
            let body = if (let Some(value) <- setter.funcBody) { value } else { continue }
            if (body.paramLists.isEmpty() || body.paramLists[0].params.isEmpty()) {
                return
            }
            let firstParam = body.paramLists[0].params[0]
            if (firstParam.typeNode.isNone()) {
                // Keep the clone as it is. The setter value's mode lives on the parameter (see
                // Collector.SetPropAccessorContext), so it does not spread through the synthesized type.
                firstParam.typeNode = ASTCloner.Clone(typeNode) as Type
            }
            AddUnitType(setter)
        }
    }

    private func AddSetterGetterInProp(cld: InheritableDecl): Unit {
        for (member in cld.GetMemberDeclPtrs()) {
            if (member.astKind != ASTKind.PROP_DECL || member.TestAttr(Attribute.IMPORTED) ||
                member.TestAttr(Attribute.FROM_COMMON_PART)) {
                continue
            }
            if (!member.TestAttr(Attribute.ABSTRACT) && !IsCommonWithoutDefault(member)) {
                continue
            }
            let propDecl = (member as PropDecl).getOrThrow()
            let getter = FuncDecl()
            getter.propDecl = Some(propDecl)
            getter.identifier = SrcIdentifier("get")
            getter.isGetter = true
            getter.CloneAttrs(propDecl)
            getter.DisableAttr(Attribute.MUT)
            getter.EnableAttr(Attribute.IMPLICIT_ADD)
            getter.EnableAttr(Attribute.COMPILER_ADD)
            if (cld.astKind == ASTKind.INTERFACE_DECL) {
                getter.EnableAttr(Attribute.PUBLIC)
            }
            let getFuncParamList = FuncParamList()
            let getFuncBody = FuncBody()
            getFuncBody.paramLists.add(getFuncParamList)
            getter.funcBody = Some(getFuncBody)
            propDecl.getters.add(getter)
            if (!propDecl.isVar) {
                continue
            }
            let setter = FuncDecl()
            setter.propDecl = Some(propDecl)
            setter.isSetter = true
            setter.identifier = SrcIdentifier("set")
            setter.CloneAttrs(propDecl)
            setter.DisableAttr(Attribute.MUT)
            setter.EnableAttr(Attribute.IMPLICIT_ADD)
            if (cld.astKind == ASTKind.INTERFACE_DECL) {
                setter.EnableAttr(Attribute.PUBLIC)
            }
            let setFuncParamList = FuncParamList()
            let param = CreateFuncParam("set")
            setFuncParamList.params.add(param)
            let setFuncBody = FuncBody()
            setFuncBody.paramLists.add(setFuncParamList)
            setter.funcBody = Some(setFuncBody)
            propDecl.setters.add(setter)
        }
    }

    private func MakeDefaultParamFunction(fp: FuncParam, funcDecl: FuncDecl,
        funcParams: ArrayList<FuncParam>): FuncDecl {
        fp.EnableAttr(Attribute.HAS_INITIAL)
        let ret = FuncDecl()
        ret.EnableAttr(Attribute.COMPILER_ADD)
        if (let Some(assignment) <- fp.assignment) {
            CopyBasicInfo(assignment, ret)
        } else {
            CopyNodeScopeInfo(ret, funcDecl)
        }
        ret.isFrozen = funcDecl.isFrozen
        CopyNodeScopeInfo(ret, funcDecl)
        ret.identifier = SrcIdentifier(fp.identifier.Val() + "." + "${funcParams.size}")

        let funcBody = FuncBody()
        funcBody.EnableAttr(Attribute.COMPILER_ADD)
        CopyNodeScopeInfo(funcBody, ret)
        let block = Block()
        block.EnableAttr(Attribute.COMPILER_ADD)
        CopyNodeScopeInfo(block, ret)
        let paramList = FuncParamList()
        paramList.EnableAttr(Attribute.COMPILER_ADD)
        CopyNodeScopeInfo(paramList, ret)
        for (param in funcParams) {
            paramList.params.add(CreateFuncParamForOptional(param))
        }
        funcBody.paramLists.add(paramList)
        funcBody.body = block
        funcBody.retType = if (let Some(typeNode) <- fp.typeNode) { ASTCloner.Clone(typeNode) as Type } else { None }

        if (let Some(assignment) <- fp.assignment) {
            if (let Some(returnExprValue) <- (ASTCloner.Clone(assignment) as Expr)) {
                let returnExpr = CreateReturnExpr(returnExprValue, Some(funcBody))
                returnExpr.begin = assignment.begin
                returnExpr.end = assignment.end
                block.body.add(returnExpr)
            }
            assignment.EnableAttr(Attribute.UNREACHABLE)
        }

        ret.funcBody = funcBody
        funcBody.funcDecl = ret
        ret.EnableAttr(Attribute.HAS_INITIAL)
        ret.EnableAttr(Attribute.IMPLICIT_ADD)
        ret.EnableAttr(Attribute.NO_REFLECT_INFO)
        ret.toBeCompiled = funcDecl.toBeCompiled
        if ((funcDecl.TestAttr(Attribute.ARKTS) || ArkTSForeignClassLikeMember(funcDecl)) &&
            IsExternalForeign(funcDecl) && let Some(body) <- funcDecl.funcBody && body.body.isNone()) {
            ret.toBeCompiled = false
        }
        ret.curFile = funcDecl.curFile
        ret.ownerFunc = Some(funcDecl)
        ret.fullPackageName = funcDecl.fullPackageName
        ret.outerDecl = funcDecl.outerDecl
        if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
            ret.EnableAttr(Attribute.STATIC)
        }
        if (funcDecl.TestAttr(Attribute.MUT)) {
            ret.EnableAttr(Attribute.MUT)
        }
        if (funcDecl.TestAttr(Attribute.GLOBAL)) {
            ret.EnableAttr(Attribute.GLOBAL)
        }
        ret.EnableAttr(Attribute.PRIVATE)
        CollectGenericParam(funcDecl, ret)
        AddCurFile(ret, file: funcDecl.curFile)
        return ret
    }

    internal func GetSingleParamFunc(funcDecl: FuncDecl): Unit {
        if (let None <- funcDecl.funcBody) {
            return
        }
        let funcBody = funcDecl.funcBody.getOrThrow()
        if (funcBody.paramLists.isEmpty() || funcDecl.TestAttr(Attribute.IMPORTED)) {
            return
        }
        let funcParams = ArrayList<FuncParam>()
        let isStatic = funcDecl.TestAttr(Attribute.STATIC)
        let metadataOnly = funcBody.body.isNone() && (funcDecl.outerDecl.map({ owner =>
            owner.HasAnno(AstAnnotationKind.ARKTS) && (IsExternalForeign(owner) || IsArkTSPreparedInterface(owner))
        }) ?? false)
        let walkFunc = { node: Node =>
            if (let Some(nestedFunc) <- (node as FuncDecl)) {
                if (isStatic) {
                    nestedFunc.EnableAttr(Attribute.STATIC)
                }
                GetSingleParamFunc(nestedFunc)
            }
            VisitAction.WALK_CHILDREN
        }
        let walkOrigin = { node: Node =>
            if (node.astKind == ASTKind.FUNC_DECL && isStatic) {
                node.EnableAttr(Attribute.STATIC)
            }
            VisitAction.WALK_CHILDREN
        }
        for (fp in funcBody.paramLists[0].params) {
            if (fp.assignment.isSome() && !fp.TestAttr(Attribute.HAS_INITIAL)) {
                if (funcDecl.op != TokenKind.ILLEGAL ||
                    funcDecl.TestAnyAttr(Attribute.OPEN, Attribute.DEFAULT) ||
                    (funcDecl.TestAttr(Attribute.ABSTRACT) && !metadataOnly)) {
                    if (let Some(diagValue) <- impl.diag) {
                        DiagCannotHaveDefaultParam(diagValue, funcDecl, fp)
                    }
                    return
                }
                if (metadataOnly) {
                    funcParams.add(fp)
                    continue
                }
                let desugarDecl = MakeDefaultParamFunction(fp, funcDecl, funcParams)
                fp.desugarDecl = Some(desugarDecl)
                let _ = Walker(desugarDecl, visitPre: walkFunc).Walk()
                if (let Some(assignment) <- fp.assignment) {
                    let _ = Walker(assignment, visitPre: walkOrigin).Walk()
                    MarkParamWithInitialValue(assignment)
                }
            }
            funcParams.add(fp)
        }
    }

    private func HasCtorForTypeDecl(decl: InheritableDecl): Bool {
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.TestAttr(Attribute.CONSTRUCTOR) && !member.TestAttr(Attribute.STATIC)) {
                return true
            }
        }
        return false
    }

    private func AddDefaultCtorIfNeeded(decl: InheritableDecl): Unit {
        if (HasCtorForTypeDecl(decl)) {
            return
        }
        AddDefaultCtor(decl)
    }

    private func AddDefaultCtor(decl: InheritableDecl): Unit {
        if (decl.astKind != ASTKind.STRUCT_DECL && decl.astKind != ASTKind.CLASS_DECL) {
            return
        }
        if (decl.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_FOREIGN_INTERFACE_HANDLE_WRAPPER)) {
            return
        }
        if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_FOREIGN_SYNTHETIC_WRAPPER,
            Attribute.JAVA_EXPORT_REGISTRY_COMPANION)) {
            return
        }
        if (decl.astKind == ASTKind.STRUCT_DECL && decl.TestAttr(Attribute.COMMON)) {
            return
        }
        if (decl.astKind == ASTKind.CLASS_DECL && decl.TestAttr(Attribute.COMMON)) {
            return
        }
        let ctor = CreateDefaultCtor(decl, isStatic: false)
        if (let Some(structDecl) <- (decl as StructDecl)) {
            if (let Some(body) <- structDecl.body) {
                body.decls.add(ctor)
            }
        } else if (let Some(classDecl) <- (decl as ClassDecl)) {
            if (let Some(body) <- classDecl.body) {
                body.decls.add(ctor)
            }
        }
    }

    private func CreateDefaultCtor(decl: InheritableDecl, isStatic!: Bool = false): FuncDecl {
        let funcBody = FuncBody()
        CopyFileID(funcBody, decl)
        let block = Block()
        CopyFileID(block, decl)
        funcBody.body = block
        let paramList = FuncParamList()
        CopyFileID(paramList, decl)
        funcBody.paramLists.add(paramList)

        let initFunc = FuncDecl()
        CopyFileID(initFunc, decl)
        initFunc.funcBody = funcBody
        funcBody.funcDecl = initFunc
        initFunc.identifier = SrcIdentifier("init")
        initFunc.identifier.SetFileID(decl.begin.fileID)
        initFunc.begin = decl.identifier.Begin()
        initFunc.end = initFunc.begin + decl.identifier.Length()
        initFunc.funcBody.getOrThrow().begin = initFunc.begin
        initFunc.funcBody.getOrThrow().end = initFunc.end
        initFunc.outerDecl = decl
        initFunc.EnableAttr(Attribute.IMPLICIT_ADD)
        initFunc.toBeCompiled = HasRecompilingMemberVar(decl, isStatic)
        if (isStatic) {
            initFunc.EnableAttr(Attribute.STATIC)
            initFunc.EnableAttr(Attribute.PRIVATE)
        } else {
            initFunc.EnableAttr(Attribute.PUBLIC)
        }
        SetCtorFuncPosition(decl, initFunc)
        initFunc.EnableAttr(Attribute.CONSTRUCTOR)
        initFunc.EnableAttr(Attribute.COMPILER_ADD)
        if (let Some(structDecl) <- (decl as StructDecl)) {
            funcBody.parentStruct = structDecl
        } else if (let Some(classDecl) <- (decl as ClassDecl)) {
            funcBody.parentClassLike = classDecl
        }
        AddCurFile(initFunc, file: decl.curFile)
        return initFunc
    }

    private func HasRecompilingMemberVar(decl: InheritableDecl, isStatic: Bool): Bool {
        var found = false
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.VAR_DECL && member.TestAttr(Attribute.STATIC) == isStatic) {
                found = true
                if (member.toBeCompiled) {
                    return true
                }
            }
        }
        return !found
    }

    private func SetCtorFuncPosition(decl: InheritableDecl, initFunc: FuncDecl): Unit {
        if (initFunc.TestAttr(Attribute.STATIC)) {
            return
        }
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC)) {
                initFunc.begin = member.begin
            }
        }
        initFunc.begin.fileID = decl.begin.fileID
    }
}
