package cjcj::codegen

import cjcj::chir.*
import std.collection.ArrayList

public enum ModalWriteKind { | ORDINARY | MAYBE_LOCAL | DEMODE }

func RegionWriteKind(ty: ArenaTypeRef): ModalWriteKind {
    return if (ty.IsLocalRegion()) { ModalWriteKind.MAYBE_LOCAL } else { ModalWriteKind.ORDINARY }
}

func ClassifyAddressWrite(ir: IRBuilder2, address: ArenaVal): ModalWriteKind {
    let local = address.AsLocalVar() ?? return ModalWriteKind.ORDINARY
    let expr = local.DefExpr() ?? return ModalWriteKind.ORDINARY
    if (let Some(field) <- expr.OfKind(ExprKind.GET_ELEMENT_REF)) {
        return ClassifyMemberWrite(ir, field.Operand(0), field.IndexPath())
    }
    if (let Some(field) <- expr.OfKind(ExprKind.GET_ELEMENT_BY_NAME)) {
        let base = field.Operand(0)
        let path = ResolveElementPathByNames(ir.GetCGModule(), base.GetType().getOrThrow(), field.NamePath()) ??
            return ModalWriteKind.ORDINARY
        return ClassifyMemberWrite(ir, base, path)
    }
    return ModalWriteKind.ORDINARY
}

func ClassifyMemberWrite(ir: IRBuilder2, base: ArenaVal, path: ArrayList<UInt64>): ModalWriteKind {
    let locationTy = base.GetType() ?? return ModalWriteKind.ORDINARY
    if (!locationTy.IsRef()) { return ModalWriteKind.ORDINARY }
    let declarations = ir.GetCGContext().declarations
    var current = locationTy.StripAllRefs()
    var ownerMode = current.row.modal
    for (i in 0..path.size) {
        let (member, demode) = ResolveWriteProjection(declarations, current, path[i]) ?? return ModalWriteKind.ORDINARY
        let data = member.StripAllRefs()
        if (i + 1 == path.size) {
            if (ownerMode == 0) { return ModalWriteKind.ORDINARY }
            if (data.IsCopyable()) { return ModalWriteKind.MAYBE_LOCAL }
            if (demode || !data.IsModal()) { return ModalWriteKind.DEMODE }
            if (ownerMode == 2 && data.row.modal == 2 &&
                (member.IsRef() || !data.IsGenericRelated())) { return ModalWriteKind.ORDINARY }
            return ModalWriteKind.MAYBE_LOCAL
        }
        // Inline projections can change the semantic mode while keeping the same storage owner.
        if (member.IsRef()) { ownerMode = data.row.modal }
        current = data
    }
    return ModalWriteKind.ORDINARY
}

private func ResolveWriteProjection(declarations: ArenaCGDeclarations, current: ArenaTypeRef,
    index: UInt64): Option<(ArenaTypeRef, Bool)> {
    if (current.IsCustomType()) {
        let fields = current.GetCustomTypeDef().GetAllInstanceVars()
        if (index >= UInt64(fields.size)) { return None }
        let member = ArenaGetInstMemberTypeByPath(declarations.interner, current.id, [index])
        return Some((declarations.TypeAt(member), fields[Int64(index)].TestAttr(Attribute.DEMODE)))
    }
    let member = if (current.IsTuple() && index < UInt64(current.row.argLen)) {
        current.GetParamType(Int64(index))
    } else if (current.IsVArray() && index < current.GetSize()) {
        current.GetElementType()
    } else {
        return None
    }
    let mode = current.row.modal
    return Some((if (mode == 0) { member } else {
        declarations.TypeAt(declarations.interner.WithModal(member.id, mode))
    }, false))
}
