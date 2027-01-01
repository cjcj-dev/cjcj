package cjcj::sema

import std.collection.*
import cjcj::ast.*

// Share cleanup selection between legality checking and lowering. A more specific
// upper bound can override the Resource declaration and change its annotations.
public func ResourceMethods(tm: TypeManager, context: Option<ASTContext>, resource: VarDecl,
    name: String): ArrayList<FuncDecl> {
    let methods = ArrayList<FuncDecl>()
    let ty = resource.GetTy() ?? return methods
    let access = CreateMemberAccess(CreateRefExpr(resource), name)
    access.curFile = resource.curFile
    access.scopeName = resource.scopeName
    let bounds = if (let Some(generic) <- (ty as GenericsTy)) {
        generic.upperBounds
    } else { ArrayList<Ty>([ty]) }
    for (bound in bounds) {
        if (!Ty.IsTyCorrect(bound)) { continue }
        let targets = FieldLookup(tm, Ty.GetDeclPtrOfTy(Some(bound)), name,
            info: LookupInfo(baseTy: Some(bound), file: resource.curFile))
        let visible = if (let Some(ctx) <- context) {
            GetAccessibleDecls(tm, ctx, access, targets)
        } else { targets }
        for (target in visible) {
            let fd = (target as FuncDecl) ?? continue
            let fn = fd.GetTy().flatMap({ t => t as FuncTy }) ?? continue
            if (!fn.paramTys.isEmpty() || fd.TestAttr(Attribute.STATIC) || methods.contains(fd)) { continue }
            methods.add(fd)
        }
    }
    if (let Some(ctx) <- context) { FilterBoundMethodReceivers(tm, ctx, access, methods) }
    return methods
}

public func SelectResourceMethod(tm: TypeManager, methods: ArrayList<FuncDecl>): Option<FuncDecl> {
    if (methods.size == 1) { return methods[0] }
    for (candidate in methods) {
        let owner = candidate.outerDecl.flatMap({ d => d.GetTy() }) ?? continue
        if (methods.all({ other =>
            other.outerDecl.flatMap({ d => d.GetTy() }).map({ ty => tm.IsSubtype(owner, ty) }) ?? false
        })) { return candidate }
    }
    return None
}
