package cjcj::sema.InheritanceChecker

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, MakeRange, SubDiagnostic}
import cjcj::basic.Range as BasicRange
import cjcj::sema.*

internal func DeclRange(decl: Decl): BasicRange {
    return MakeRange(decl.begin, decl.end)
}

internal func DeclIdentifierRange(decl: Decl): BasicRange {
    if (!decl.identifier.Empty() && !decl.identifier.ZeroPos()) {
        return MakeRange(decl.identifier.Begin(), decl.identifier.End())
    }
    return DeclRange(decl)
}

internal func DeclKindText(decl: Decl): String {
    return DeclKindToString(decl)
}

internal func OrderedUniqueDecls<T>(values: ArrayList<T>): ArrayList<T> where T <: Decl {
    if (values.size < 2) { return values }
    let seen = HashSet<Decl>()
    let ordered = ArrayList<T>(values.size)
    for (decl in values) {
        if (seen.add(decl)) { ordered.add(decl) }
    }
    sort(ordered, by: { left: T, right: T =>
        if (InheritanceDeclLessByPosition(left, right)) { Ordering.LT }
        else if (InheritanceDeclLessByPosition(right, left)) { Ordering.GT }
        else { Ordering.EQ }
    }, stable: true)
    return ordered
}

internal func OrderedUniqueTypes(values: ArrayList<Ty>): ArrayList<Ty> {
    if (values.size < 2) { return values }
    let ordered = ArrayList<Ty>(values.size)
    // SameTy also recognizes structurally equal types created outside the canonical type table.
    let buckets = HashMap<String, ArrayList<Ty>>()
    for (ty in values) {
        let key = if (ty.IsAny()) { "Any" } else if (ty.IsNominal()) { ty.name } else { ty.kindIndex.toString() }
        if (let Some(bucket) <- buckets.get(key)) {
            if (bucket.any({ other => SameTy(ty, other) })) { continue }
            bucket.add(ty)
        } else {
            buckets[key] = ArrayList<Ty>([ty])
        }
        ordered.add(ty)
    }
    sort(ordered, by: { left: Ty, right: Ty =>
        if (CompTyByNames(left, right)) { Ordering.LT }
        else if (CompTyByNames(right, left)) { Ordering.GT }
        else { Ordering.EQ }
    }, stable: true)
    return ordered
}

internal func StringifyInconsistentTypes(inconsistentTypes: ModalTySet, childTy!: Option<FuncTy> = None): String {
    let types = ArrayList<ModalMemberTy>()
    for (value in inconsistentTypes.values) {
        if ((let Some(child) <- childTy) && value.mode == child.retMode && SameTy(value.ty, child.retTy)) { continue }
        types.add(value)
    }
    sort(types, by: { left: ModalMemberTy, right: ModalMemberTy =>
        if (CompTyByNames(left.ty, right.ty)) { Ordering.LT }
        else if (CompTyByNames(right.ty, left.ty)) { Ordering.GT }
        else { left.mode.WireValue().compare(right.mode.WireValue()) }
    }, stable: true)
    let text = StringBuilder()
    for (value in types) {
        if (text.size > 0) { text.append("', '") }
        text.append(Ty.GetTypesToStableStr(ArrayList<Ty>([value.ty]), "") + value.mode.Suffix())
    }
    return "'${text}'"
}

private func ParamIdentifierRange(param: FuncParam): BasicRange {
    return MakeRange(param.GetIdentifierPos(), param.identifier.Val())
}

internal func DiagnoseParameterName(diag: DiagnosticEngine, parent: FuncDecl, child: FuncDecl): Unit {
    // C++: StructInheritanceChecker.cpp:97-123 uses the node-and-range diagnostic overload.
    let builder = DiagnoseRefactor(
        diag,
        DiagKindRefactor.sema_param_named_mismatched,
        child,
        DeclIdentifierRange(child)
    )
    if (let Some(parentBody) <- parent.funcBody) {
        if (let Some(childBody) <- child.funcBody) {
            if (!parentBody.paramLists.isEmpty() && !childBody.paramLists.isEmpty()) {
                let parentParams = parentBody.paramLists[0].params
                let childParams = childBody.paramLists[0].params
                if (parentParams.size == childParams.size) {
                    for (idx in 0..parentParams.size) {
                        let parentParam = parentParams[idx]
                        let childParam = childParams[idx]
                        if (!parentParam.isNamedParam && childParam.isNamedParam) {
                            builder.AddHint(
                                ParamIdentifierRange(childParam),
                                arguments: [
                                    "this named parameter conflicts with the corresponding positional parameter in the supertype"
                                ]
                            )
                        } else if (parentParam.isNamedParam && !childParam.isNamedParam) {
                            builder.AddHint(
                                ParamIdentifierRange(childParam),
                                arguments: [
                                    "this positional parameter conflicts with the corresponding named parameter in the supertype"
                                ]
                            )
                        } else if (parentParam.isNamedParam && childParam.isNamedParam &&
                            parentParam.identifier != childParam.identifier) {
                            builder.AddHint(
                                ParamIdentifierRange(childParam),
                                arguments: [
                                    "the corresponding parameter in the supertype is named '" +
                                        parentParam.identifier.Val() + "'"
                                ]
                            )
                        }
                    }
                }
            }
        }
    }
    builder.AddNote(DeclIdentifierRange(parent), "the corresponding function of the supertype is")
    // C++: DiagnosticEngine.cpp:314-338 emits DiagnosticBuilder on destruction.
    builder.Emit()
}

private func VisibilityToString(decl: Decl): String {
    if (decl.TestAttr(Attribute.PUBLIC)) {
        return "public"
    }
    if (decl.TestAttr(Attribute.PROTECTED)) {
        return "protected"
    }
    if (decl.TestAttr(Attribute.PRIVATE)) {
        return "private"
    }
    return "internal"
}

internal func DiagWeakVisibility(
    diag: DiagnosticEngine,
    parent: Decl,
    child: Decl,
    diagNode: Decl
): Unit {
    let parentRange = DeclIdentifierRange(parent)
    let childRange = DeclIdentifierRange(child)
    let range = MakeRangeForDeclIdentifier(diagNode)
    let childHint = "the visibility of the deriving '" + child.identifier.Val() + "' is '" + VisibilityToString(child) + "'"
    let builder = diag.DiagnoseRefactor(DiagKindRefactor.sema_weak_visibility, range)
    if (let Some(macroCall) <- diagNode.curMacroCall) {
        if (let Some(invocation) <- macroCall.GetConstInvocation()) {
            diag.AddMacroCallNote(builder.diagnostic, invocation.macroCallDiagInfo, range.begin)
        }
    }
    if (SameDecl(child, diagNode)) {
        builder.AddMainHintArguments([childHint])
    } else {
        builder.AddMainHintArguments(["'" + child.identifier.Val() + "' is inherited"])
        let childNote = SubDiagnostic(childRange, "the deriving '" + child.identifier.Val() + "' is defined here")
        childNote.AddMainHint(childRange, childHint)
        builder.AddNote(childNote)
    }
    let parentNote = SubDiagnostic(
        parentRange,
        "the visibility of the base '" + parent.identifier.Val() + "' is '" + VisibilityToString(parent) + "'"
    )
    if (let Some(parentOuter) <- parent.outerDecl) {
        if (parentOuter.astKind == ASTKind.INTERFACE_DECL) {
            parentNote.AddMainHint(parentRange, "the base '" + parent.identifier.Val() + "' is in 'interface'")
        }
    }
    builder.AddNote(parentNote)
    builder.Emit()
}

internal func InheritedDisplayName(decl: Decl): String {
    if (let Some(ty) <- decl.GetTy()) {
        if (ty.IsNominal()) {
            return ty.name
        }
        return ty.String()
    }
    return decl.identifier.Val()
}

internal func InheritedTypeString(decl: Decl): String {
    if (let Some(ty) <- decl.GetTy()) {
        return ty.String()
    }
    return InheritedDisplayName(decl)
}

internal func CountByDecl(members: ArrayList<MemberSignature>, decl: Decl): Int64 {
    var count: Int64 = 0
    for (member in members) {
        if (let Some(memberDecl) <- member.decl) {
            if (SameDecl(memberDecl, decl)) {
                count++
            }
        }
    }
    return count
}

internal func UnimplementedIdentifier(member: MemberSignature): String {
    if (let Some(memberDecl) <- member.decl) {
        let name = "'" + memberDecl.identifier.Val() + "'"
        if (let Some(memberTy) <- member.ty) {
            return name + ", of type: " + memberTy.String()
        }
        return name
    }
    return "''"
}
