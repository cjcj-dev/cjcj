package cjcj::ast

import std.collection.*

private func HashNominalTy(ty: Ty, declHash: Int64): Int64 {
    var out: Int64 = 0
    out = hashCombine(out, ty.name.hashCode())
    for (i in 0..ty.TypeArgCount()) {
        out = hashCombine(out, ty.TypeArgAt(i).objectId.hashCode())
    }
    out = hashCombine(out, declHash)
    return out
}

public open class ClassLikeTy <: Ty {
    public var commonDecl: Option<ClassLikeDecl> = None
    public let directSubtypes = ArrayList<Ty>(0)
    public func HasDirectSubtypes(): Bool { return !directSubtypes.isEmpty() }

    public init(kind: TypeKind, decl: ClassLikeDecl, args: Array<Ty>) {
        super(kind, args: args)
        commonDecl = decl
    }

    public init(kind: TypeKind, decl: ClassLikeDecl, argCapacity!: Int64 = 0) {
        super(kind, argCapacity: argCapacity)
        commonDecl = decl
    }

    public open func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        return ArrayList<InterfaceTy>(0)
    }
}

public class InterfaceTy <: ClassLikeTy {
    public var declPtr: Option<InterfaceDecl> = None
    public var decl: Option<InterfaceDecl> = None

    public init(name: String, decl: InterfaceDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_INTERFACE, decl, typeArgs)
        this.name = name
        this.declPtr = decl
        this.decl = decl
    }

    public override func String(): String {
        return "Interface-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightInterface) <- (right as InterfaceTy)) {
            if (typeArgs.size != rightInterface.typeArgs.size || name != rightInterface.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightInterface.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightInterface.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightInterface.declPtr.isNone()
        }
        return false
    }

    public func GetGenericTy(): Option<InterfaceTy> {
        if (let Some(interfaceDecl) <- declPtr) {
            if (let Some(_) <- interfaceDecl.generic) {
                if (let Some(ty) <- interfaceDecl.GetTy()) {
                    return ty as InterfaceTy
                }
            }
        }
        return None
    }

    public override func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(interfaceDecl) <- decl) {
            return interfaceDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }
}

public open class ClassTy <: ClassLikeTy {
    public var declPtr: Option<ClassDecl> = None
    public var decl: Option<ClassDecl> = None

    public init(name: String, decl: ClassDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_CLASS, decl, typeArgs)
        this.name = name
        this.declPtr = decl
        this.decl = decl
    }

    public func GetSuperClassTy(): Option<ClassTy> {
        if (let Some(classDecl) <- decl) {
            for (typeNode in classDecl.inheritedTypes) {
                if (let Some(ty) <- typeNode.GetTy()) {
                    if (let Some(classTy) <- (ty as ClassTy)) {
                        return classTy
                    }
                }
            }
        }
        return None
    }

    public func GetGenericTy(): Option<ClassTy> {
        if (let Some(classDecl) <- declPtr) {
            if (let Some(_) <- classDecl.generic) {
                if (let Some(ty) <- classDecl.GetTy()) {
                    return ty as ClassTy
                }
            }
        }
        return None
    }

    public override func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(classDecl) <- decl) {
            return classDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }

    public open override func String(): String {
        return "Class-" + name + PrintTypeArgs()
    }

    public open override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 0)
    }

    public open override operator func ==(right: Ty): Bool {
        if (right is ClassThisTy) {
            return false
        }
        if (let Some(rightClass) <- (right as ClassTy)) {
            if (typeArgs.size != rightClass.typeArgs.size || name != rightClass.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightClass.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightClass.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightClass.declPtr.isNone()
        }
        return false
    }
}

public class ClassThisTy <: ClassTy {
    public init(name: String, decl: ClassDecl, typeArgs: Array<Ty>) {
        super(name, decl, typeArgs)
    }

    public override func String(): String {
        return "This"
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 1)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightThis) <- (right as ClassThisTy)) {
            if (typeArgs.size != rightThis.typeArgs.size || name != rightThis.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightThis.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightThis.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightThis.declPtr.isNone()
        }
        return false
    }
}

public class TypeAliasTy <: Ty {
    public var declPtr: Option<TypeAliasDecl> = None

    public init(name: String, decl: TypeAliasDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE, args: typeArgs)
        this.name = name
        declPtr = decl
    }

    public override func String(): String {
        return "TypeAlias-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightAlias) <- (right as TypeAliasTy)) {
            if (typeArgs.size != rightAlias.typeArgs.size || name != rightAlias.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightAlias.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightAlias.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightAlias.declPtr.isNone()
        }
        return false
    }
}

public class GenericsTy <: Ty {
    public var decl: Option<GenericParamDecl> = None
    public let upperBounds = ArrayList<Ty>(0)
    public func HasUpperBounds(): Bool { return !upperBounds.isEmpty() }
    public var isUpperBoundLegal: Bool = true
    public var lowerBound: Option<Ty> = None
    public var isAliasParam: Bool = false
    public var isPlaceholder: Bool = false
    public var placeholderGeneration: UInt64 = 0u64

    public init(name: String, decl: GenericParamDecl) {
        super(TypeKind.TYPE_GENERICS)
        this.name = name
        this.decl = decl
        generic = true
    }

    public override func String(): String {
        return "Generics-" + name
    }

    public override func Hash(): Int64 {
        var out = 0
        if (let Some(genericDecl) <- decl) {
            out = hashCombine(out, genericDecl.hashCode())
        }
        return out
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightGeneric) <- (right as GenericsTy)) {
            if (let Some(leftDecl) <- decl) {
                if (let Some(rightDecl) <- rightGeneric.decl) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightGeneric.decl.isNone()
        }
        return false
    }
}

public open class EnumTy <: Ty {
    public var declPtr: Option<EnumDecl> = None
    public var decl: Option<EnumDecl> = None
    public let fieldMap = HashMap<String, Int64>(0)
    public func HasFieldMap(): Bool { return !fieldMap.isEmpty() }
    public var hasCorrespondRefEnumTy: Bool = false

    public init(name: String, decl: EnumDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_ENUM, args: typeArgs)
        this.name = name
        declPtr = decl
        this.decl = decl
    }

    public func IsNonExhaustive(): Bool {
        if (let Some(enumDecl) <- decl) {
            return enumDecl.hasEllipsis
        }
        return false
    }

    public func GetGenericTy(): Option<EnumTy> {
        if (let Some(enumDecl) <- declPtr) {
            if (let Some(_) <- enumDecl.generic) {
                if (let Some(ty) <- enumDecl.GetTy()) {
                    return ty as EnumTy
                }
            }
        }
        return None
    }

    public func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(enumDecl) <- decl) {
            return enumDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }

    public open override func String(): String {
        return "Enum-" + name + PrintTypeArgs()
    }

    public open override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 0)
    }

    public open override operator func ==(right: Ty): Bool {
        if (right is RefEnumTy) {
            return false
        }
        if (let Some(rightEnum) <- (right as EnumTy)) {
            if (typeArgs.size != rightEnum.typeArgs.size || name != rightEnum.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightEnum.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightEnum.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightEnum.declPtr.isNone()
        }
        return false
    }
}

public class RefEnumTy <: EnumTy {
    public init(name: String, decl: EnumDecl, typeArgs: Array<Ty>) {
        super(name, decl, typeArgs)
        hasCorrespondRefEnumTy = true
    }

    public override func String(): String {
        return "Enum-" + name + PrintTypeArgs() + "(asRef)"
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 1)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightRefEnum) <- (right as RefEnumTy)) {
            if (typeArgs.size != rightRefEnum.typeArgs.size || name != rightRefEnum.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightRefEnum.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightRefEnum.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightRefEnum.declPtr.isNone()
        }
        return false
    }
}

public class StructTy <: Ty & Equatable<StructTy> {
    public var declPtr: Option<StructDecl> = None
    public var decl: Option<StructDecl> = None

    public init(name: String, decl: StructDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_STRUCT, args: typeArgs)
        this.name = name
        declPtr = decl
        this.decl = decl
    }

    public override func String(): String {
        return "Struct-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightStruct) <- (right as StructTy)) {
            if (typeArgs.size != rightStruct.typeArgs.size || name != rightStruct.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightStruct.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightStruct.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightStruct.declPtr.isNone()
        }
        return false
    }

    public operator func ==(right: StructTy): Bool {
        return (this as Ty) == (right as Ty)
    }

    public func GetGenericTy(): Option<StructTy> {
        if (let Some(structDecl) <- declPtr) {
            if (let Some(_) <- structDecl.generic) {
                if (let Some(ty) <- structDecl.GetTy()) {
                    return ty as StructTy
                }
            }
        }
        return None
    }

    public func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(structDecl) <- decl) {
            return structDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }
}
