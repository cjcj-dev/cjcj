package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

// Modal interface defaults merge by specificity instead of by the plain rule. A std built with --local-mode-api adds
// `@local!`/`@local?` defaults next to plain members (Equatable<T>'s `!=`, Comparable<T>'s `==` over Equal<T>'s,
// Collection<T>'s `isEmpty`, InputStream's `read`, ...), and a type listing a sub-interface together with one of
// its supers (cjcj utils' UnicodeCharRange <: Comparable & Equatable, packages/utils/src/Unicode.cj:109) reaches
// them twice. Code outside local mode cannot spell an override, so only unrelated modal defaults conflict; the
// upstream rule (cangjie_compiler src/Sema/InheritanceChecker/MergeInheritedMemberHelper.cpp:191) stays for
// plain members.
// The unresolved defaults are kept as a set (MemberSignature.modalConflicts): supers merge in name order, so whether
// a later interface settles an earlier conflict depends on every default involved, not only on the selected one.
internal func InterfaceOuter(decl: Decl): Option<InheritableDecl> {
    let outer = decl.outerDecl ?? return None
    if (outer.astKind != ASTKind.INTERFACE_DECL) { return None }
    return outer as InheritableDecl
}

private func InheritsInterface(sub: InheritableDecl, sup: InheritableDecl): Bool {
    for (superDecl in sub.GetAllSuperDecls()) {
        if (SameDecl(superDecl, sup) && !SameDecl(superDecl, sub)) { return true }
    }
    return false
}

// A property has a default implementation when its accessors do.
internal func HasDefaultImpl(decl: Decl): Bool {
    if (let Some(propDecl) <- (decl as PropDecl)) {
        if (!propDecl.getters.isEmpty()) { return propDecl.getters[0].TestAttr(Attribute.DEFAULT) }
        if (!propDecl.setters.isEmpty()) { return propDecl.setters[0].TestAttr(Attribute.DEFAULT) }
    }
    return decl.TestAttr(Attribute.DEFAULT)
}

private func IsModalDefault(decl: Decl): Bool {
    return HasModalInputs(decl) && HasDefaultImpl(decl)
}

// The modal default `general` is overridden by `specific`, declared in a sub-interface of its interface.
private func IsOverriddenModalDefault(general: Decl, specific: Decl): Bool {
    if (!IsModalDefault(general) || !IsModalDefault(specific)) { return false }
    let generalOuter = InterfaceOuter(general) ?? return false
    let specificOuter = InterfaceOuter(specific) ?? return false
    return InheritsInterface(specificOuter, generalOuter)
}

internal func GetModalDefaults(signature: MemberSignature): ArrayList<Decl> {
    if (!signature.modalConflicts.isEmpty()) { return signature.modalConflicts }
    let defaults = ArrayList<Decl>()
    if (let Some(decl) <- signature.decl) {
        if (IsModalDefault(decl)) { defaults.add(decl) }
    }
    return defaults
}

internal func IsConcreteMember(decl: Decl): Bool {
    return !HasDefaultImpl(decl) && !decl.TestAttr(Attribute.ABSTRACT)
}

internal func OverridesModalDefault(signature: MemberSignature, general: Decl): Bool {
    return GetModalDefaults(signature).any({ specific => IsOverriddenModalDefault(general, specific) })
}

// Distinct modal defaults of both signatures that no other one of them overrides. More than one is a conflict.
internal func MergeModalDefaults(parent: MemberSignature, child: MemberSignature): ArrayList<Decl> {
    let all = ArrayList<Decl>()
    for (defaults in [GetModalDefaults(parent), GetModalDefaults(child)]) {
        for (decl in defaults) {
            if (!all.any({ other => SameDecl(decl, other) })) { all.add(decl) }
        }
    }
    let result = ArrayList<Decl>()
    for (decl in all) {
        if (!all.any({ other => IsOverriddenModalDefault(decl, other) })) { result.add(decl) }
    }
    return result
}
