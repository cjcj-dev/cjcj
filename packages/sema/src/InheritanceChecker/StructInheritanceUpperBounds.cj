package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

extend StructInheritanceChecker {
    internal func CheckAllUpperBoundsConfliction(): Unit {
        let genericsWithConstraint = ArrayList<Generic>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (node.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(generic) <- (node as Generic)) {
                if (!generic.genericConstraints.isEmpty()) {
                    genericsWithConstraint.add(generic)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            return VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        for (generic in genericsWithConstraint) {
            CheckUpperBoundsConfliction(generic)
        }
    }

    private func CheckUpperBoundsConfliction(generic: Generic): Unit {
        for (gc in generic.genericConstraints) {
            if (let None <- gc.refType) {
                continue
            }
            if (let Some(typeNode) <- gc.refType) {
                if (let Some(gTy) <- typeNode.GetTy()) {
                if (let Some(genericTy) <- (gTy as GenericsTy)) {
                    if (let Some(genericDecl) <- genericTy.decl) {
                        if (genericDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                            continue
                        }
                    }
                    if (genericTy.upperBounds.isEmpty()) {
                        continue
                    }
                    var classTy: Option<Ty> = None
                    for (upper in genericTy.upperBounds) {
                        if (upper.IsClass()) {
                            if (let Some(existing) <- classTy) {
                                if (typeManager.IsSubtype(upper, existing)) {
                                    classTy = upper
                                }
                            } else {
                                classTy = upper
                            }
                        }
                    }
                    let inheritedMembers = MemberMap()
                    for (upper in genericTy.upperBounds) {
                        if (!upper.IsInterface()) {
                            continue
                        }
                        if (let Some(interfaceDecl) <- Ty.GetInheritableDeclPtrOfTy(upper)) {
                            if (structInheritedMembers.contains(interfaceDecl)) {
                                MergeInheritedMembers(inheritedMembers, GetStoredMembersForDecl(interfaceDecl), upper, inheritedInterfaces: true)
                            }
                        }
                    }
                    if (let Some(realClassTy) <- classTy) {
                        if (let Some(classDecl) <- Ty.GetInheritableDeclPtrOfTy(realClassTy)) {
                            if (let Some(curFile) <- generic.curFile) {
                                let classMembers = GetInheritedSuperMembers(classDecl, realClassTy, curFile)
                                MergeInheritedMembers(inheritedMembers, classMembers, realClassTy, inheritedInterfaces: true)
                            }
                        }
                    }
                    for (entry in inheritedMembers.OrderedEntries()) {
                        if (!entry.signature.inconsistentTypes.IsEmpty()) {
                            DiagnoseInheritedInsconsistType(entry.signature, gc)
                        }
                    }
                }
                }
            }
        }
    }
}
