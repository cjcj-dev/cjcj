package cjcj::sema

import std.collection.*
import cjcj::ast.*

public class ParamTyAtIndex {
    public var ty: Ty
    public var index: Int64

    public init(ty: Ty, index: Int64) {
        this.ty = ty
        this.index = index
    }
}

public func InitializeFuncParamTy(param: FuncParam): Unit {
    if ((let Some(typeNode) <- param.typeNode) && (let Some(paramTy) <- typeNode.GetTy())) {
        param.SetTy(paramTy)
    }
}

private func GetFrozenParamTy(param: FuncParam): Ty {
    let ty = param.GetTy()
    if (Ty.IsInitialTy(ty)) { throw DeferBodyToSerialException() }
    return ty.getOrThrow()
}

public func GetFuncBodyParamTys(fb: FuncBody, typeManager!: Option<TypeManager> = None): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    if (fb.paramLists.isEmpty()) {
        return out
    }
    let readOnly = typeManager.map({ tm => tm.IsBodyWorker() }) ?? false
    for (param in fb.paramLists[0].params) {
        if (!readOnly) { InitializeFuncParamTy(param) }
        out.add(if (readOnly) { GetFrozenParamTy(param) } else { param.GetTy() ?? TypeManager.GetInvalidTy() })
    }
    return out
}

public func GetParamTys(fd: FuncDecl, typeManager!: Option<TypeManager> = None): ArrayList<Ty> {
    if (fd.TestAttr(Attribute.IMPORTED)) {
        if (let Some(fdTy) <- fd.GetTy()) {
            if (let Some(funcTy) <- (fdTy as FuncTy)) {
                let importedParamTys = ArrayList<Ty>()
                for (paramTy in funcTy.paramTys) {
                    importedParamTys.add(paramTy)
                }
                return importedParamTys
            }
        }
    }
    if (let Some(body) <- fd.funcBody) {
        return GetFuncBodyParamTys(body, typeManager: typeManager)
    }
    return ArrayList<Ty>()
}

public func GetParamTyAccordingToArgName(fd: FuncDecl, argName: String,
    typeManager!: Option<TypeManager> = None): Option<ParamTyAtIndex> {
    if (argName.isEmpty()) {
        return None
    }
    let params = (BodyParamList(fd) ?? return None).params
    for (idx in 0..params.size) {
        let param = params[idx]
        if (param.identifier.Val() != argName) { continue }
        if (!fd.TestAttr(Attribute.IMPORTED) && (typeManager.map({ tm => tm.IsBodyWorker() }) ?? false)) {
            return Some(ParamTyAtIndex(GetFrozenParamTy(param), idx))
        }
        let ty = param.typeNode.flatMap({ node => node.GetTy() }) ?? (param.GetTy() ?? TypeManager.GetInvalidTy())
        return Some(ParamTyAtIndex(ty, idx))
    }
    return None
}

public func GetArgName(fd: FuncDecl, arg: FuncArg): String {
    if (arg.TestAttr(Attribute.IMPLICIT_ADD)) {
        if (let Some(body) <- fd.funcBody) {
            if (!body.paramLists.isEmpty() && !body.paramLists[0].params.isEmpty()) {
                let lastParam = body.paramLists[0].params[body.paramLists[0].params.size - 1]
                if (lastParam.isNamedParam) {
                    return lastParam.identifier.Val()
                }
            }
        }
        return ""
    }
    return if (arg.name.Empty()) { "" } else { arg.name.Val() }
}

public func GetCurrentGeneric(fd: FuncDecl, ce: CallExpr): Option<Generic> {
    if (let Some(body) <- fd.funcBody) {
        if (let Some(generic) <- body.generic) {
            return Some(generic)
        }
    }
    if (let Some(outer) <- fd.outerDecl) {
        if (IsTypeObjectCreation(fd, ce)) {
            return outer.GetGeneric()
        }
    }
    return None
}

// C++ src/Sema/TypeCheckUtil.cpp:693-724 GetTyVars.
public func GetTyVars(fd: FuncDecl, ce: CallExpr, ignoreContext: Bool): ArrayList<GenericsTy> {
    let result = ArrayList<GenericsTy>()
    if (let Some(generic) <- GetCurrentGeneric(fd, ce)) {
        for (typeParameter in generic.typeParameters) {
            if (let Some(genericTy) <- (typeParameter.GetTy().getOrThrow() as GenericsTy)) {
                result.add(genericTy)
            }
        }
    }
    if (ignoreContext) { return result }
    let member = ((ce.baseFunc ?? return result) as MemberAccess) ?? return result
    let base = member.baseExpr ?? return result
    let staticMember = fd.TestAttr(Attribute.STATIC) && (fd.outerDecl.map({ outer =>
        outer.GetGeneric().isSome() && outer.IsNominalDecl()
    }) ?? false)
    let enumConstructor = base.GetTarget().map({ target =>
        target.GetGeneric().isSome() && target.TestAttr(Attribute.ENUM_CONSTRUCTOR)
    }) ?? false
    if (!staticMember && !enumConstructor) { return result }
    for (typeParameter in fd.outerDecl.getOrThrow().GetGeneric().getOrThrow().typeParameters) {
        if (let Some(genericTy) <- (typeParameter.GetTy().getOrThrow() as GenericsTy)) {
            result.add(genericTy)
        }
    }
    return result
}

public func GetParamTysInArgsOrder(typeManager: TypeManager, ce: CallExpr, fd: FuncDecl): ArrayList<Ty> {
    let body = fd.funcBody ?? return ArrayList<Ty>(0)
    if (body.paramLists.isEmpty()) {
        return ArrayList<Ty>(0)
    }
    let params = body.paramLists[0].params
    var namedCoverage: Option<Array<Bool>> = None
    let tyInArgOrder = ArrayList<Ty>(ce.args.size)
    for (argIdx in 0..ce.args.size) {
        let argName = GetArgName(fd, ce.args[argIdx])
        if (argName.isEmpty()) {
            if (namedCoverage.isSome()) {
                return ArrayList<Ty>(0)
            }
            if (argIdx < params.size) {
                tyInArgOrder.add(params[argIdx].GetTy() ?? TypeManager.GetInvalidTy())
            } else if (fd.TestAttr(Attribute.C)) {
                tyInArgOrder.add(typeManager.GetCTypeTy())
            } else {
                return ArrayList<Ty>(0)
            }
        } else {
            let paramInfo = GetParamTyAccordingToArgName(fd, argName, typeManager: Some(typeManager)) ??
                return ArrayList<Ty>(0)
            let covered = if (let Some(existing) <- namedCoverage) {
                existing
            } else {
                let created = Array<Bool>(params.size, { i => i < argIdx || params[i].TestAttr(Attribute.HAS_INITIAL) })
                namedCoverage = Some(created)
                created
            }
            tyInArgOrder.add(paramInfo.ty)
            if (paramInfo.index < covered.size) {
                covered[paramInfo.index] = true
            }
        }
    }
    if (let Some(covered) <- namedCoverage) {
        for (hasTy in covered) {
            if (!hasTy) { return ArrayList<Ty>(0) }
        }
    } else {
        for (index in ce.args.size..params.size) {
            if (!params[index].TestAttr(Attribute.HAS_INITIAL)) { return ArrayList<Ty>(0) }
        }
    }
    return tyInArgOrder
}

private func IsTypeObjectCreation(fd: FuncDecl, ce: CallExpr): Bool {
    let isTypeNameCall = ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION
    return (isTypeNameCall && fd.TestAttr(Attribute.CONSTRUCTOR)) || fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)
}
