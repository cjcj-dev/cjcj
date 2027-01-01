package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GetUsableGetterForProperty, GetUsableSetterForProperty, TypeManager}

// C++ std::pair + HashPair (include/cangjie/Utils/Utils.h:60). A tuple is not Hashable.
public struct ClassInterfaceKey <: Hashable & Equatable<ClassInterfaceKey> {
    public let classDecl: ClassLikeDecl
    public let interfaceDecl: InterfaceDecl

    public init(classDecl: ClassLikeDecl, interfaceDecl: InterfaceDecl) {
        this.classDecl = classDecl
        this.interfaceDecl = interfaceDecl
    }

    public operator func ==(right: ClassInterfaceKey): Bool {
        return classDecl == right.classDecl && interfaceDecl == right.interfaceDecl
    }

    public operator func !=(right: ClassInterfaceKey): Bool {
        return !(this == right)
    }

    public func hashCode(): Int64 {
        return classDecl.hashCode() ^ interfaceDecl.hashCode()
    }
}

public class DeclsToPrepare {
    public let functions: ArrayList<FuncDecl> = ArrayList<FuncDecl>()
    public let properties: ArrayList<PropDecl> = ArrayList<PropDecl>()
    public let interfacesWithDefaults: ArrayList<InterfaceDecl> = ArrayList<InterfaceDecl>()
    public let classWithInterfaceDefaults: HashMap<ClassInterfaceKey, Option<ExtendDecl>> =
        HashMap<ClassInterfaceKey, Option<ExtendDecl>>()

    public init() {}
}

private func IsMemberOfGenericDecl(decl: Decl): Bool {
    let outer = decl.outerDecl ?? return false
    return outer.TestAttr(Attribute.GENERIC) || outer.genericDecl.isSome()
}

private func MarkFuncMockSupportedIfNeeded(decl: FuncDecl): Unit {
    if ((decl.IsStaticOrGlobal() || decl.TestAttr(Attribute.IN_EXTEND)) &&
        decl.TestAttr(Attribute.GENERIC) && !IsMemberOfGenericDecl(decl)) {
        decl.EnableAttr(Attribute.MOCK_SUPPORTED)
    }
}

private func MakeOpenToMockIfNeeded(decl: Decl): Unit {
    if (let Some(outer) <- decl.outerDecl && !outer.IsClassLikeDecl()) { return }
    if (!decl.TestAttr(Attribute.OPEN) && !decl.TestAttr(Attribute.ABSTRACT)) {
        decl.EnableAttr(Attribute.OPEN)
        decl.EnableAttr(Attribute.OPEN_TO_MOCK)
    }
}

private func HasDefaults(interfaceDecl: InterfaceDecl): Bool {
    for (memberDecl in interfaceDecl.GetMemberDecls()) {
        if (memberDecl.astKind == ASTKind.FUNC_DECL && memberDecl.TestAttr(Attribute.DEFAULT)) {
            return true
        }
    }
    return false
}

private func FindInterfacesWithDefaults(decl: InheritableDecl): ArrayList<InterfaceDecl> {
    let result = ArrayList<InterfaceDecl>()
    for (inherited in decl.GetAllSuperDecls()) {
        let decl = Ty.GetDeclPtrOfTy(inherited.GetTy()) ?? continue
        if (let Some(iface) <- (decl as InterfaceDecl) && HasDefaults(iface)) {
            result.add(iface)
        }
    }
    return result
}

private func GetExtendedClassDecl(extendDecl: ExtendDecl): Option<ClassLikeDecl> {
    let extended = extendDecl.extendedType ?? return None
    let decl = Ty.GetDeclPtrOfTy(extended.GetTy()) ?? return None
    return decl as ClassLikeDecl
}

public func CreateThisRefForMockSupport(targetClass: ClassLikeDecl): RefExpr {
    let thisRef = CreateRefExpr(SrcIdentifier("this"), targetClass.GetTy(), INVALID_POSITION, ArrayList<Type>())
    thisRef.ref.target = targetClass
    return thisRef
}

// C++: Sema/Test/MockSupportManager.cpp:949-965.
public func CreateRefForFieldAccess(outerDecl: Decl, kind: AccessorKind): RefExpr {
    let outerClassDecl = (outerDecl as ClassDecl).getOrThrow()
    if (kind == AccessorKind.STATIC_FIELD_GETTER || kind == AccessorKind.STATIC_FIELD_SETTER) {
        let refExpr = CreateRefExpr(outerClassDecl)
        if (let Some(generic) <- outerDecl.generic) {
            for (param in generic.typeParameters) {
                refExpr.instTys.add(MockTypeOf(param))
            }
        }
        return refExpr
    }
    return CreateThisRefForMockSupport(outerClassDecl)
}

public func IsFieldOrVariable(kind: AccessorKind): Bool {
    return kind == AccessorKind.FIELD_GETTER || kind == AccessorKind.FIELD_SETTER ||
        kind == AccessorKind.STATIC_FIELD_GETTER || kind == AccessorKind.STATIC_FIELD_SETTER ||
        kind == AccessorKind.TOP_LEVEL_VARIABLE_GETTER || kind == AccessorKind.TOP_LEVEL_VARIABLE_SETTER
}

public func IsStaticField(kind: AccessorKind): Bool {
    return kind == AccessorKind.STATIC_FIELD_GETTER || kind == AccessorKind.STATIC_FIELD_SETTER
}

public func IsTopLevelField(kind: AccessorKind): Bool {
    return kind == AccessorKind.TOP_LEVEL_VARIABLE_GETTER || kind == AccessorKind.TOP_LEVEL_VARIABLE_SETTER
}

public func ExtractLastDesugaredExpr(expr: Expr): Expr {
    var lastDesugaredExpr = expr
    while (let Some(desugared) <- lastDesugaredExpr.desugarExpr) {
        lastDesugaredExpr = desugared
    }
    return lastDesugaredExpr
}

public func IsStaticClassMember(decl: Option<Decl>): Bool {
    let member = decl ?? return false
    if (!member.TestAttr(Attribute.STATIC)) { return false }
    let outer = member.outerDecl ?? return false
    return outer.astKind == ASTKind.CLASS_DECL
}

public func IsClassLikeOrGeneric(ty: Ty): Bool {
    return ty.IsClassLike() || ty.IsGeneric()
}

private func ContainsDecl(decls: ArrayList<Decl>, target: Decl): Bool {
    for (decl in decls) {
        if (SameDecl(decl, target)) {
            return true
        }
    }
    return false
}

public class MockSupportManager {
    let typeManager: TypeManager
    let mockUtils: MockUtils
    private let usedInternalDecls: ArrayList<Decl> = ArrayList<Decl>()

    // C++: Sema/Test/MockSupportManager.cpp:49-53.
    public init(typeManager: TypeManager, mockUtils: MockUtils) {
        this.typeManager = typeManager
        this.mockUtils = mockUtils
    }

    public static func IsDeclOpenToMock(decl: Decl): Bool {
        return decl.TestAttr(Attribute.OPEN) && decl.TestAttr(Attribute.OPEN_TO_MOCK)
    }

    public static func DoesClassLikeSupportMocking(classLikeToCheck: ClassLikeDecl): Bool {
        if (classLikeToCheck.astKind == ASTKind.INTERFACE_DECL || classLikeToCheck.TestAttr(Attribute.MOCK_SUPPORTED)) {
            return true
        }
        if (!classLikeToCheck.TestAttr(Attribute.OPEN) && !classLikeToCheck.TestAttr(Attribute.ABSTRACT)) {
            return false
        }
        for (superDecl in classLikeToCheck.GetAllSuperDecls()) {
            for (member in superDecl.GetMemberDecls()) {
                if (member.TestAttr(Attribute.CONSTRUCTOR)) {
                    continue
                }
                if (!member.TestAttr(Attribute.OPEN) && !member.TestAttr(Attribute.ABSTRACT)) {
                    return false
                }
            }
        }
        return true
    }

    public static func NeedEraseAccessorTypes(decl: Decl): Bool {
        if (let Some(outer) <- decl.outerDecl &&
            (outer.linkage == Linkage.INTERNAL || decl.TestAttr(Attribute.HAS_INITIAL))) {
            return false
        }
        return MockUtils.MayContainInternalTypes(decl.GetTy())
    }

    public func WriteUsedInternalDecl(decl: Decl): Unit {
        if (!ContainsDecl(usedInternalDecls, decl)) {
            usedInternalDecls.add(decl)
        }
    }

    public func IsUsedInternalDecl(decl: Decl): Bool {
        return ContainsDecl(usedInternalDecls, decl)
    }

    public func UsedInternalDecls(): ArrayList<Decl> {
        return ArrayList<Decl>(usedInternalDecls)
    }

    public static func NeedToSearchCallsToReplaceWithAccessors(node: Node): Bool {
        let decl = (node as Decl) ?? return true
        if (MockUtils.IsMockAccessor(decl)) { return false }
        let fn = (decl as FuncDecl) ?? return true
        let outer = fn.outerDecl ?? return true
        return !outer.TestAttr(Attribute.GENERIC) || !IsStaticInitializer(fn)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1167-1180.
    public func IsMemberAccessOnThis(memberAccess: MemberAccess): Bool {
        let base = memberAccess.baseExpr ?? return false
        return (base as RefExpr).map({ ref => ref.isThis }) ?? false
    }

    public static func MarkNodeMockSupportedIfNeeded(node: Node): Unit {
        if (let Some(decl) <- (node as Decl)) {
            if (!MockUtils.CanMock(node)) {
                return
            }
            if (decl is ClassDecl) {
                decl.EnableAttr(Attribute.MOCK_SUPPORTED)
                MakeOpenToMockIfNeeded(decl)
                return
            }
            let isFunctionOrProperty = decl.astKind == ASTKind.FUNC_DECL || decl.astKind == ASTKind.PROP_DECL
            if (isFunctionOrProperty && !MockUtils.IsMockAccessorRequired(decl) &&
                !decl.IsStaticOrGlobal() && !decl.TestAttr(Attribute.CONSTRUCTOR)) {
                decl.EnableAttr(Attribute.MOCK_SUPPORTED)
                MakeOpenToMockIfNeeded(decl)
                if (let Some(propMember) <- (decl as PropDecl)) {
                    if (let Some(getter) <- GetUsableGetterForProperty(propMember)) {
                        MakeOpenToMockIfNeeded(getter)
                    }
                    if (propMember.isVar) {
                        if (let Some(setter) <- GetUsableSetterForProperty(propMember)) {
                            MakeOpenToMockIfNeeded(setter)
                        }
                    }
                }
                return
            }
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                MarkFuncMockSupportedIfNeeded(funcDecl)
            }
        }
    }

    public static func MarkMockAccessorWithAttributes(decl: Decl, accessLevel: AccessLevel): Unit {
        decl.DisableAttr(Attribute.GENERIC_INSTANTIATED)
        decl.EnableAttr(Attribute.OPEN)
        decl.DisableAttr(Attribute.PRIVATE)
        decl.DisableAttr(Attribute.PROTECTED)
        decl.DisableAttr(Attribute.PUBLIC)
        decl.DisableAttr(Attribute.INTERNAL)
        decl.EnableAttr(GetAttrByAccessLevel(accessLevel))
        decl.EnableAttr(Attribute.GENERATED_TO_MOCK)
        decl.EnableAttr(Attribute.COMPILER_ADD)
        decl.EnableAttr(Attribute.IN_CLASSLIKE)
    }

    public func CollectDeclsToPrepare(decl: Decl, decls: DeclsToPrepare): Unit {
        for (member in decl.GetMemberDecls()) {
            if (let Some(propDecl) <- (member as PropDecl)) {
                decls.properties.add(propDecl)
            } else {
                CollectDeclsToPrepare(member, decls)
            }
        }
        if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
            if (HasDefaults(interfaceDecl)) {
                decls.interfacesWithDefaults.add(interfaceDecl)
                let key = ClassInterfaceKey(interfaceDecl, interfaceDecl)
                if (!decls.classWithInterfaceDefaults.contains(key)) {
                    decls.classWithInterfaceDefaults[key] = None<ExtendDecl>
                }
            }
            return
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            for (interfaceDecl in FindInterfacesWithDefaults(classDecl)) {
                let key = ClassInterfaceKey(classDecl, interfaceDecl)
                if (!decls.classWithInterfaceDefaults.contains(key)) {
                    decls.classWithInterfaceDefaults[key] = None<ExtendDecl>
                }
            }
            return
        }
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(classDecl) <- GetExtendedClassDecl(extendDecl)) {
                for (interfaceDecl in FindInterfacesWithDefaults(extendDecl)) {
                    let key = ClassInterfaceKey(classDecl, interfaceDecl)
                    if (!decls.classWithInterfaceDefaults.contains(key)) {
                        decls.classWithInterfaceDefaults[key] = Some(extendDecl)
                    }
                }
            }
            return
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (!decl.IsStaticOrGlobal() && !funcDecl.TestAttr(Attribute.IN_EXTEND)) {
                return
            }
            if (decl.IsConst()) {
                return
            }
            if (decl.TestAnyAttr(Attribute.PRIVATE, Attribute.MAIN_ENTRY)) {
                return
            }
            decls.functions.add(funcDecl)
        }
    }
}

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:177-221.
    public func PrepareDecls(decls: DeclsToPrepare): Unit {
        for (decl in decls.interfacesWithDefaults) {
            if (decl.fullPackageName.startsWith("std.")) {
                continue
            }
            PrepareInterfaceDecl(decl)
        }

        for (decl in decls.properties) {
            let getter = GetUsableGetterForProperty(decl).getOrThrow()
            if (getter.outerDecl != decl.outerDecl) {
                continue
            }
            PrepareStaticDecl(getter)
            if (decl.isVar) {
                let setter = GetUsableSetterForProperty(decl).getOrThrow()
                if (setter.outerDecl != decl.outerDecl) {
                    continue
                }
                PrepareStaticDecl(setter)
            }
            decl.EnableAttr(Attribute.MOCK_SUPPORTED)
        }

        for ((classInterfaceDecl, extendDecl) in decls.classWithInterfaceDefaults) {
            PrepareClassLikeWithDefaults(classInterfaceDecl.classDecl, classInterfaceDecl.interfaceDecl, extendDecl)
        }

        for (decl in decls.functions) {
            if (IsExternalForeign(decl) && IsUsedInternalDecl(decl) &&
                !decl.funcBody.getOrThrow().paramLists[0].hasVariableLenArg) {
                let wrapperDecl = CreateForeignFunctionAccessorDecl(decl)
                mockUtils.AttachGeneratedDecl(wrapperDecl, decl)
                PrepareStaticDecl(wrapperDecl)
            } else {
                PrepareStaticDecl(decl)
            }
        }
    }
}
