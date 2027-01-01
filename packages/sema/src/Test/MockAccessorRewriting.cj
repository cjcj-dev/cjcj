package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GetUsableGetterForProperty, GetUsableSetterForProperty, TypeManager}
import cjcj::utils.{CJC_ABORT_WITH_MSG, CJC_ASSERT}

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:1660-1686.
    private func GenerateAccessorCallForTopLevelVariable(
        nameRefExpr: NameReferenceExpr, kind: AccessorKind): Option<CallExpr> {
        let target = nameRefExpr.GetTarget() ?? return None
        return GenerateAccessorCallForTopLevelVariable(target, kind, nameRefExpr.curFile)
    }

    private func GenerateAccessorCallForTopLevelVariable(globalDecl: Decl,
        kind: AccessorKind, curFile: Option<File>): Option<CallExpr> {
        let accessorDecl = mockUtils.FindTopLevelAccessor(globalDecl, kind) ?? return None
        let signature = accessorDecl.GetTy().flatMap({ ty => ty as FuncTy }) ?? return None
        let accessorCall = CallExpr()
        accessorCall.SetTy(signature.retTy)
        accessorCall.resolvedFunction = accessorDecl
        accessorCall.baseFunc = CreateRefExpr(accessorDecl)
        accessorCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        accessorCall.curFile = curFile
        return Some(accessorCall)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1705-1767.
    private func GenerateAccessorCallForField(
        nameRefExpr: NameReferenceExpr, kind: AccessorKind): Option<CallExpr> {
        let baseExpr: Option<Expr> = if (let Some(memberAccess) <- (nameRefExpr as MemberAccess)) {
            let base = memberAccess.baseExpr ?? return None
            Some((ASTCloner.Clone(base) as Expr) ?? return None)
        } else {
            None
        }
        let target = nameRefExpr.GetTarget() ?? return None
        let ty = nameRefExpr.GetTy() ?? return None
        return GenerateAccessorCallForField(baseExpr, target, ty, kind, nameRefExpr.curFile)
    }

    private func GenerateAccessorCallForField(baseExpr: Option<Expr>, memberDecl: Decl,
        memberRefTy: Ty, kind: AccessorKind, curFile: Option<File>): Option<CallExpr> {
        let owner = memberDecl.outerDecl ?? return None
        let found = mockUtils.FindAccessorForMemberAccess(owner.GetTy(), Some(memberDecl), kind) ?? return None
        let accessorDecl = (found as FuncDecl) ?? return None

        let accessorCall = CallExpr()
        let nameRefExpr: NameReferenceExpr = if (let Some(base) <- baseExpr) {
            CreateMemberAccess(base, accessorDecl)
        } else {
            CreateRefExpr(accessorDecl)
        }
        nameRefExpr.curFile = curFile
        nameRefExpr.SetTarget(Some(accessorDecl))
        nameRefExpr.callOrPattern = accessorCall

        if (kind == AccessorKind.FIELD_GETTER || kind == AccessorKind.STATIC_FIELD_GETTER) {
            nameRefExpr.SetTy(typeManager.GetFunctionTy([], memberRefTy))
            accessorCall.SetTy(memberRefTy)
        } else if (kind == AccessorKind.FIELD_SETTER || kind == AccessorKind.STATIC_FIELD_SETTER) {
            nameRefExpr.SetTy(typeManager.GetFunctionTy(
                [memberRefTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
            accessorCall.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        } else {
            CJC_ABORT_WITH_MSG("Unhadled accessor kind")
        }

        accessorCall.resolvedFunction = accessorDecl
        accessorCall.baseFunc = nameRefExpr
        accessorCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        accessorCall.curFile = curFile
        return Some(accessorCall)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1688-1695.
    private func GenerateGetterCall(nameRefExpr: NameReferenceExpr): Option<CallExpr> {
        let kind = GetVarDeclGetterAccessorKind(nameRefExpr.GetTarget() ?? return None)
        if (kind == AccessorKind.TOP_LEVEL_VARIABLE_GETTER) {
            return GenerateAccessorCallForTopLevelVariable(nameRefExpr, kind)
        }
        return GenerateAccessorCallForField(nameRefExpr, kind)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1697-1704.
    private func GenerateSetterCall(nameRefExpr: NameReferenceExpr): Option<CallExpr> {
        let kind = GetVarDeclSetterAccessorKind(nameRefExpr.GetTarget() ?? return None)
        if (kind == AccessorKind.TOP_LEVEL_VARIABLE_SETTER) {
            return GenerateAccessorCallForTopLevelVariable(nameRefExpr, kind)
        }
        return GenerateAccessorCallForField(nameRefExpr, kind)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1386-1397.
    private func ReplaceRefExprWithGetAccessor(refExpr: RefExpr): Option<Expr> {
        let call = GenerateGetterCall(refExpr) ?? return None
        call.sourceExpr = refExpr
        refExpr.desugarExpr = call
        return call
    }

    private func ReplaceRefExprFieldSetWithAccessor(
        refExpr: RefExpr, isInConstructor: Bool): Option<CallExpr> {
        let target = refExpr.GetTarget() ?? return None
        if (target.TestAttr(Attribute.GLOBAL)) { return GenerateSetterCall(refExpr) }
        if (isInConstructor && !target.TestAttr(Attribute.STATIC)) { return None }
        if (let None <- target.outerDecl) { return None }
        return GenerateSetterCall(refExpr)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1599-1608.
    private func ReplaceMemberAccessFieldSetWithAccessor(
        memberAccess: MemberAccess, isInConstructor: Bool): Option<CallExpr> {
        if (let None <- memberAccess.target) { return None }
        if (isInConstructor && IsMemberAccessOnThis(memberAccess)) {
            return None
        }
        return GenerateSetterCall(memberAccess)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1640-1658.
    private func GenerateBlockForAssignExpr(
        assignExpr: AssignExpr, accessorCall: CallExpr): Block {
        let tmpVar = CreateTmpVarDecl(
            Some(MockUtils.CreateType(MockTypeOf(assignExpr.rightExpr.getOrThrow()))),
            assignExpr.rightExpr)
        let tmpVarRef = CreateRefExpr(tmpVar)
        tmpVarRef.curFile = tmpVar.curFile
        accessorCall.args.add(CreateFuncArg(
            CloneMockNode(tmpVarRef)))
        accessorCall.sourceExpr = assignExpr

        let blockNodes = ArrayList<Node>()
        blockNodes.add(tmpVar)
        blockNodes.add(accessorCall)
        let block = CreateBlock(blockNodes,
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
        block.EnableAttr(Attribute.GENERATED_TO_MOCK)
        block.EnableAttr(Attribute.COMPILER_ADD)
        return block
    }

    // C++: Sema/Test/MockSupportManager.cpp:1356-1384.
    private func ReplaceRefExpr(refExpr: RefExpr): Option<Expr> {
        let target = refExpr.GetTarget() ?? return None
        if (refExpr.TestAttr(Attribute.LEFT_VALUE) || target.astKind != ASTKind.VAR_DECL) { return None }
        if (!target.TestAnyAttr(Attribute.GLOBAL, Attribute.STATIC) && let None <- target.outerDecl) { return None }
        return ReplaceRefExprWithGetAccessor(refExpr)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1410-1422.
    private func GenerateDesugarFuncArg(funcArg: FuncArg, varDecl: VarDecl): FuncArg {
        let ret = funcArg
        CopyBasicInfo(funcArg, ret)
        ret.expr = CreateRefExpr(varDecl)
        ret.SetTy(mockUtils.WrapTy2CPointer(MockTypeOf(varDecl)))
        ret.name = funcArg.name
        ret.withInout = funcArg.withInout
        ret.EnableAttr(Attribute.COMPILER_ADD)
        ret.EnableAttr(Attribute.GENERATED_TO_MOCK)
        return ret
    }

    // C++: Sema/Test/MockSupportManager.cpp:1433-1510.
    private func ReplaceInoutFuncArgWithAccessor(callExpr: CallExpr): Option<Expr> {
        let accessorGetCalls = ArrayList<Node>()
        let accessorSetCalls = ArrayList<Expr>()
        let exprClonedExpr = CloneMockNode(callExpr)
        exprClonedExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)
        exprClonedExpr.EnableAttr(Attribute.COMPILER_ADD)

        for ((index, arg) in callExpr.args.iterator().enumerate()) {
            if (!arg.withInout) {
                continue
            }
            let ref = arg.expr.flatMap({ e => e as NameReferenceExpr }) ?? continue
            let target = ref.GetTarget() ?? continue
            if (!(ref is MemberAccess || ref is RefExpr)) { continue }
            if (!IsStaticClassMember(target) && !(ref is RefExpr && target.TestAttr(Attribute.GLOBAL))) {
                continue
            }
            let accessorGet = GenerateGetterCall(ref) ?? continue
            let accessorSet = GenerateSetterCall(ref) ?? continue
            let tmpVarDecl = CreateTmpVarDecl(
                Some(MockUtils.CreateType(MockTypeOf(arg))), Some(accessorGet))
            tmpVarDecl.isVar = true
            let tmpVarRef = CreateRefExpr(tmpVarDecl)
            tmpVarRef.curFile = tmpVarDecl.curFile
            accessorSet.args.add(CreateFuncArg(
                CloneMockNode(tmpVarRef)))
            let replacedFuncArg = CreateFuncArg(
                CloneMockNode(tmpVarRef))
            replacedFuncArg.withInout = arg.withInout
            accessorSetCalls.add(accessorSet)

            if (let Some(args) <- exprClonedExpr.desugarArgs) {
                args[index] = GenerateDesugarFuncArg(replacedFuncArg, tmpVarDecl)
            }
            exprClonedExpr.args[index] = replacedFuncArg
            accessorGetCalls.add(tmpVarDecl)
        }

        let callExprResult = CreateTmpVarDecl(
            Some(MockUtils.CreateType(MockTypeOf(exprClonedExpr))), Some(exprClonedExpr))
        let refExprResult = CreateRefExpr(callExprResult)
        refExprResult.curFile = callExprResult.curFile
        let blockNodes = ArrayList<Node>()
        blockNodes.add(all: accessorGetCalls)
        blockNodes.add(callExprResult)
        for (setterCall in accessorSetCalls) {
            blockNodes.add(setterCall)
        }
        blockNodes.add(refExprResult)
        callExpr.desugarExpr = CreateBlock(blockNodes, callExpr.GetTy())
        return None
    }

    // C++: Sema/Test/MockSupportManager.cpp:1371-1384.
    private func ReplaceCallExpr(callExpr: CallExpr): Option<Expr> {
        if (callExpr.TestAttr(Attribute.GENERATED_TO_MOCK)) {
            return None
        }
        for (arg in callExpr.args) {
            if (arg.withInout) {
                return ReplaceInoutFuncArgWithAccessor(callExpr)
            }
        }
        return None
    }

    // C++: Sema/Test/MockSupportManager.cpp:1184-1260.
    private func TransformAccessorCallForMutOperation(
        originalNre: NameReferenceExpr, replacedNre: Expr, topLevelExpr: Expr): Unit {
        let mutCall = (topLevelExpr as CallExpr).flatMap({ call => call.resolvedFunction })
            .map({ fn => fn.TestAttr(Attribute.MUT) }) ?? false
        CJC_ASSERT(topLevelExpr is AssignExpr || mutCall)

        let tmpVarDecl = CreateTmpVarDecl(Some(MockUtils.CreateType(MockTypeOf(replacedNre))),
            Some(CloneMockNode(replacedNre)))
        tmpVarDecl.isVar = true
        let tmpVarRefToMutate = CreateRefExpr(tmpVarDecl)
        tmpVarRefToMutate.ref.identifier = tmpVarDecl.identifier
        tmpVarRefToMutate.curFile = replacedNre.curFile
        tmpVarRefToMutate.SetTy(MockTypeOf(originalNre))

        let newTopLevelExpr = CloneMockNode(topLevelExpr)
        let mutBaseExpr: Expr = if (let Some(callExpr) <- (newTopLevelExpr as CallExpr)) {
            callExpr.baseFunc.getOrThrow()
        } else if (let Some(assignExpr) <- (newTopLevelExpr as AssignExpr)) {
            assignExpr.leftValue.getOrThrow()
        } else {
            CJC_ABORT_WITH_MSG("Unexpected top-level mut expression")
            topLevelExpr
        }
        let tmpVarRefToAssign = CloneMockNode(tmpVarRefToMutate)
        CJC_ASSERT(mutBaseExpr.astKind == ASTKind.MEMBER_ACCESS)
        let mutMemberAccess = (mutBaseExpr as MemberAccess).getOrThrow()
        mutMemberAccess.baseExpr = tmpVarRefToMutate

        let mutResultVarDecl = CreateTmpVarDecl(
            Some(MockUtils.CreateType(MockTypeOf(newTopLevelExpr))), Some(newTopLevelExpr))
        let mutResultVarRef = CreateRefExpr(mutResultVarDecl)
        mutResultVarRef.ref.identifier = mutResultVarDecl.identifier
        mutResultVarRef.curFile = replacedNre.curFile
        let ty = MockTypeOf(topLevelExpr)

        let newOriginalMa = CloneMockNode(originalNre)
        newOriginalMa.desugarExpr = None
        let backAssignExpr = CreateAssignExpr(newOriginalMa, tmpVarRefToAssign)
        backAssignExpr.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let _ = ReplaceFieldSetWithAccessor(backAssignExpr, false)
        backAssignExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)

        let nodes = ArrayList<Node>()
        nodes.add(tmpVarDecl)
        nodes.add(mutResultVarDecl)
        nodes.add(backAssignExpr)
        nodes.add(CreateReturnExpr(mutResultVarRef, None))
        let paramLists = ArrayList<FuncParamList>()
        paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
        let lambda = CreateLambdaExpr(CreateFuncBody(paramLists,
            Some(MockUtils.CreateType(MockTypeOf(replacedNre))),
            Some(CreateBlock(nodes, Some(ty))), Some(ty)))
        lambda.SetTy(typeManager.GetFunctionTy([], ty))
        lambda.funcBody.getOrThrow().SetTy(MockTypeOf(lambda))
        topLevelExpr.desugarExpr = CreateCallExpr(lambda, ArrayList<FuncArg>(), None,
            Some(ty), CallKind.CALL_INVALID)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1262-1272.
    private func ReplaceSubMemberAccessWithAccessor(memberAccess: MemberAccess,
        isInConstructor: Bool, topLevelMutExpr!: Option<Expr> = None): Unit {
        let baseExpr = memberAccess.baseExpr ?? return;
        if (let Some(nre) <- (ExtractLastDesugaredExpr(baseExpr) as NameReferenceExpr)) {
            let replacedNre = ReplaceExprWithAccessor(
                nre, isInConstructor, isSubMemberAccess: true)
            if (let Some(top) <- topLevelMutExpr && let Some(replacement) <- replacedNre) {
                TransformAccessorCallForMutOperation(nre, replacement, top)
            }
        }
    }

    // C++: Sema/Test/MockSupportManager.cpp:1533-1548.
    private func ReplaceFieldGetWithAccessor(
        memberAccess: MemberAccess, isInConstructor: Bool): Option<Expr> {
        ReplaceSubMemberAccessWithAccessor(memberAccess, isInConstructor)
        if (let None <- memberAccess.target) { return None }
        if (isInConstructor && IsMemberAccessOnThis(memberAccess)) {
            return None
        }
        if (let Some(accessorCall) <- GenerateGetterCall(memberAccess)) {
            accessorCall.sourceExpr = memberAccess
            memberAccess.desugarExpr = accessorCall
            return memberAccess.desugarExpr
        }
        return None
    }

    // C++: Sema/Test/MockSupportManager.cpp:1512-1531.
    private func ReplaceMemberAccessWithAccessor(
        memberAccess: MemberAccess, isInConstructor: Bool): Option<Expr> {
        let call = memberAccess.callOrPattern.flatMap({ node => node as CallExpr })
        let parentMutExpr: Option<Expr> = if (let Some(parent) <- call && let Some(fn) <- parent.resolvedFunction &&
            fn.TestAttr(Attribute.MUT) && let Some(owner) <- MockUtils.GetOuterDecl(fn) && owner is StructDecl) {
            Some<Expr>(parent)
        } else { None }
        ReplaceSubMemberAccessWithAccessor(
            memberAccess, isInConstructor, topLevelMutExpr: parentMutExpr)
        if (isInConstructor && IsMemberAccessOnThis(memberAccess)) {
            return None
        }

        let base = memberAccess.baseExpr ?? return None
        let target = memberAccess.target ?? return None
        if (let Some(fn) <- (target as FuncDecl) && let Some(sourceProperty) <- fn.propDecl) {
            let found = mockUtils.FindAccessorForMemberAccess(base.GetTy(), Some(sourceProperty), AccessorKind.METHOD) ?? return None
            let property = (found as PropDecl) ?? return None
            if (fn.isGetter) {
                memberAccess.target = GetUsableGetterForProperty(property) ?? return None
            } else if (fn.isSetter) {
                memberAccess.target = GetUsableSetterForProperty(property) ?? return None
            }
            return memberAccess
        }
        if (let Some(accessor) <- mockUtils.FindAccessorForMemberAccess(base.GetTy(), target, AccessorKind.METHOD)) {
            memberAccess.target = accessor
            if (let Some(parent) <- call && let Some(fn) <- (accessor as FuncDecl)) {
                parent.resolvedFunction = fn
            }
        }
        return memberAccess
    }

    // C++: Sema/Test/MockSupportManager.cpp:1300-1319.
    private func ReplaceMemberAccess(member: MemberAccess,
        isInConstructor: Bool, isSubMemberAccess: Bool): Option<Expr> {
        let target = member.target ?? return None
        if (target.astKind == ASTKind.VAR_DECL) {
            let isLeftValue = member.TestAttr(Attribute.LEFT_VALUE) ||
                (!member.isAlone && !isSubMemberAccess)
            if (isLeftValue) {
                return None
            }
            return ReplaceFieldGetWithAccessor(member, isInConstructor)
        }
        return ReplaceMemberAccessWithAccessor(member, isInConstructor)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1610-1638.
    private func ReplaceFieldSetWithAccessor(
        assignExpr: AssignExpr, isInConstructor: Bool): Option<Expr> {
        let left = assignExpr.leftValue ?? return None
        let setter = match (left) {
            case ref: RefExpr => ReplaceRefExprFieldSetWithAccessor(ref, isInConstructor) ?? return None
            case member: MemberAccess =>
                if (let Some(call) <- ReplaceMemberAccessFieldSetWithAccessor(member, isInConstructor)) {
                    call
                } else {
                    let owner = member.target.flatMap({ target => target.outerDecl })
                    let mutating = owner.map({ decl => decl is StructDecl }) ?? false
                    ReplaceSubMemberAccessWithAccessor(member, isInConstructor,
                        topLevelMutExpr: if (mutating) { Some<Expr>(assignExpr) } else { None })
                    return assignExpr
                }
            case _ => return None
        }
        assignExpr.desugarExpr = GenerateBlockForAssignExpr(assignExpr, setter)
        return assignExpr.desugarExpr
    }

    // C++: Sema/Test/MockSupportManager.cpp:1321-1354.
    private func ReplaceAssignment(
        assignment: AssignExpr, isInConstructor: Bool): Option<Expr> {
        if (assignment.TestAttr(Attribute.GENERATED_TO_MOCK)) {
            return None
        }
        let left = assignment.leftValue ?? return None
        left.EnableAttr(Attribute.LEFT_VALUE)
        if (assignment.isCompound) {
            let member = (left as MemberAccess) ?? return None
            let owner = member.target.flatMap({ target => target.outerDecl }) ?? return None
            if (!(owner is StructDecl)) { return None }
            ReplaceSubMemberAccessWithAccessor(member, isInConstructor, topLevelMutExpr: Some<Expr>(assignment))
            return assignment.desugarExpr
        }
        return ReplaceFieldSetWithAccessor(assignment, isInConstructor)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1274-1298.
    public func ReplaceExprWithAccessor(originalExpr: Expr,
        isInConstructor: Bool, isSubMemberAccess!: Bool = false): Option<Expr> {
        let expr = ExtractLastDesugaredExpr(originalExpr)
        return match (expr) {
            case member: MemberAccess => ReplaceMemberAccess(member, isInConstructor, isSubMemberAccess)
            case assignment: AssignExpr => ReplaceAssignment(assignment, isInConstructor)
            case ref: RefExpr => ReplaceRefExpr(ref)
            case call: CallExpr => ReplaceCallExpr(call)
            case _ => None
        }
    }
}
