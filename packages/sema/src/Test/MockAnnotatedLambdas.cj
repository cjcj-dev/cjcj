package cjcj::sema.Test

import cjcj::ast.*
import cjcj::sema.{GetUsableGetterForProperty, GetUsableSetterForProperty, GenerateTypeMapping, TypeSubst}
import cjcj::utils.CJC_ASSERT

extend MockManager {
    // C++: Sema/Test/MockManager.cpp:1447-1483.
    private func FindDefaultAccessor(original: FuncDecl, baseFunc: MemberAccess): Option<FuncDecl> {
        if (!original.TestAttr(Attribute.DEFAULT)) { return None }
        let outer = original.outerDecl ?? return None
        let iface = (outer as InterfaceDecl) ?? return None
        let accessor = mockUtils.FindGlobalDecl<InterfaceDecl>(iface.curFile.getOrThrow(),
            iface.identifier.Val() + MockUtils.defaultAccessorSuffix) ?? return None
        let baseTy = MockTypeOf(baseFunc.baseExpr.getOrThrow())
        let name = mockUtils.Mangle(original) + MockUtils.defaultAccessorSuffix
        if (let Some(extension) <- typeManager.GetExtendDeclByInterface(baseTy, MockTypeOf(accessor))) {
            let implementation = mockUtils.FindMemberDecl<FuncDecl>(extension, name) ??
                throw IllegalStateException("missing default accessor " + name)
            return Some(implementation)
        }
        let base = Ty.GetDeclOfTy(Some(baseTy)) ?? return None
        return mockUtils.FindMemberDecl<FuncDecl>(base, name)
    }

    // C++: Sema/Test/MockManager.cpp:1485-1523.
    private func GenerateCallHandlerForMethodWithDefault(callExpr: CallExpr, target: FuncDecl): Unit {
        let maExpr = callExpr.baseFunc.flatMap({ base => base as MemberAccess }) ??
            throw IllegalStateException("expected a default method call")
        let accessorDecl = match (FindDefaultAccessor(target, maExpr)) {
            case Some(accessor) => accessor
            case None =>
                if (target.TestAttr(Attribute.STATIC) ||
                    (target.outerDecl.map({ d => d.astKind == ASTKind.EXTEND_DECL }) ?? false)) {
                    GenerateCallHandlerForStaticDecl(target, callExpr)
                }
                return
        }
        let accessorMa = CreateMemberAccess(CloneMockNode(maExpr.baseExpr.getOrThrow()), accessorDecl)
        let typeMapping = if (let Some(types) <- maExpr.GetInstantiationTypesOrNone()) {
            accessorMa.instTys.add(all: types)
            GenerateTypeMapping(accessorDecl, types)
        } else {
            TypeSubst()
        }
        accessorMa.SetTy(typeManager.GetInstantiatedTy(MockTypeOf(accessorDecl), typeMapping))
        let call = CloneMockNode(callExpr)
        call.baseFunc = accessorMa
        call.resolvedFunction = accessorDecl
        if (target.TestAttr(Attribute.STATIC)) {
            GenerateCallHandlerForStaticDecl(accessorDecl, call)
        } else {
            GenerateCallHandlerForStaticDecl(accessorDecl, call,
                declForInfo: callExpr.resolvedFunction)
        }
        callExpr.desugarExpr = call
    }

    // C++: Sema/Test/MockManager.cpp:1586-1601.
    private func HandleMockAnnotatedLambdaWithCall(callExpr: CallExpr): Unit {
        let target = callExpr.resolvedFunction.getOrThrow()
        CJC_ASSERT(ShouldHandleMockAnnotatedLambdaValue(target))
        if (IsInterfaceDefault(target)) {
            GenerateCallHandlerForMethodWithDefault(callExpr, target)
            return
        }
        GenerateCallHandlerForStaticDecl(target, callExpr)
    }

    // C++: Sema/Test/MockManager.cpp:1603-1626.
    private func HandleMockAnnotatedLambdaWithMemberAccess(
        ma: MemberAccess, injectTo: Expr): Unit {
        let target = ma.target.flatMap({ decl => decl as VarDeclAbstract }) ??
            throw IllegalStateException("expected a mock field or property")
        CJC_ASSERT(target.IsStaticOrGlobal())
        let getterDecl: FuncDecl = if (let Some(propDecl) <- (target as PropDecl)) {
            GetUsableGetterForProperty(propDecl).getOrThrow()
        } else {
            mockUtils.FindAccessor(Some(ma), Some(target),
                GetVarDeclGetterAccessorKind(target)).getOrThrow()
        }
        GenerateCallHandlerForStaticDecl(getterDecl, injectTo)

        if (target.isVar) {
            let setter: FuncDecl = if (let Some(propDecl) <- (target as PropDecl)) {
                GetUsableSetterForProperty(propDecl).getOrThrow()
            } else {
                mockUtils.FindAccessor(Some(ma), ma.target,
                    GetVarDeclSetterAccessorKind(target)).getOrThrow()
            }
            GenerateCallHandlerForStaticDecl(setter, injectTo)
        }
    }

    // C++: Sema/Test/MockManager.cpp:1628-1646.
    private func HandleMockAnnotatedLambdaWithRefExpr(
        refExpr: RefExpr, injectTo: Expr): Unit {
        let target = refExpr.GetTarget().flatMap({ decl => decl as VarDecl }) ??
            throw IllegalStateException("expected a mock variable")
        CJC_ASSERT(target.IsStaticOrGlobal())
        let getter = mockUtils.FindTopLevelAccessor(target, AccessorKind.TOP_LEVEL_VARIABLE_GETTER) ??
            throw IllegalStateException("missing getter for " + target.identifier.Val())
        GenerateCallHandlerForStaticDecl(getter, injectTo)
        if (target.isVar) {
            let setter = mockUtils.FindTopLevelAccessor(target, AccessorKind.TOP_LEVEL_VARIABLE_SETTER) ??
                throw IllegalStateException("missing setter for " + target.identifier.Val())
            GenerateCallHandlerForStaticDecl(setter, injectTo)
        }
    }

    // C++: Sema/Test/MockManager.cpp:1648-1655.
    private func HandleMockAnnotatedLambdaWithAssignExpr(assignExpr: AssignExpr): Unit {
        match (assignExpr.leftValue.getOrThrow()) {
            case ref: RefExpr => HandleMockAnnotatedLambdaWithRefExpr(ref, assignExpr)
            case access: MemberAccess => HandleMockAnnotatedLambdaWithMemberAccess(access, assignExpr)
            case _ => ()
        }
    }

    // C++: Sema/Test/MockManager.cpp:1573-1584.
    public func HandleMockAnnotatedLambdaValue(expr: Expr): Unit {
        match (expr) {
            case call: CallExpr => HandleMockAnnotatedLambdaWithCall(call)
            case access: MemberAccess => HandleMockAnnotatedLambdaWithMemberAccess(access, access)
            case ref: RefExpr => HandleMockAnnotatedLambdaWithRefExpr(ref, ref)
            case assign: AssignExpr => HandleMockAnnotatedLambdaWithAssignExpr(assign)
            case _ => ()
        }
    }
}
