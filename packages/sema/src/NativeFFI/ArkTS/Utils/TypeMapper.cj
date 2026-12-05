// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.*
import cjcj::ast.*
import cjcj::modules.SemaImportManager

private let scalars = HashSet<String>(["Int8", "Int16", "Int32", "UInt8", "UInt16", "UInt32",
    "Float16", "Float32", "Float64", "Rune", "Int64", "UInt64", "BigInt", "Bool", "String", "Unit", "Nothing"])

public func ArkTSScalarName(ty: Option<Ty>): String {
    if (!Ty.IsTyCorrect(ty)) { return "" }
    let t = ty.getOrThrow()
    if (t.IsString() && Ty.GetDeclPtrOfTy(t)?.fullPackageName == "std.core") { return "String" }
    if (t.IsRune()) { return "Rune" }
    if (t.IsInteger() || t.IsFloating() || t.IsBoolean() || t.IsUnitOrNothing()) {
        let name = Ty.ToString(t)
        return if (scalars.contains(name)) { name } else { "" }
    }
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(t)) {
        if (decl.fullPackageName == "std.math.numeric" && decl.identifier.Val() == "BigInt") { return "BigInt" }
    }
    return ""
}

public func ArkTSDeferredExternalTypeName(ty: Option<Ty>): String {
    if (!Ty.IsTyCorrect(ty)) { return "" }
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(ty)) {
        if (decl.fullPackageName == ARKTS_PRESET_PACKAGE && decl.identifier.Val() == "ArkTSType") {
            return "ArkTSType"
        }
    }
    for (arg in ty.getOrThrow().typeArgs) {
        let name = ArkTSDeferredExternalTypeName(arg)
        if (!name.isEmpty()) { return name }
    }
    return ""
}

public func IsArkTSPreparedInterface(decl: Decl): Bool {
    return decl is InterfaceDecl && decl.TestAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
}

public func IsArkTSInterfaceImpl(decl: Decl): Bool {
    return decl is ClassDecl && decl.TestAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
}

public func ArkTSInterfaceImplName(decl: Decl): String { decl.identifier.Val() + "$arkts_impl" }

public func ArkTSInterfaceImpl(decl: Decl, imports: Option<SemaImportManager>): Option<ClassDecl> {
    if (!IsArkTSPreparedInterface(decl)) { return None }
    let name = ArkTSInterfaceImplName(decl)
    if (let Some(mgr) <- imports) {
        if (let Some(impl) <- mgr.GetImportedDecl<ClassDecl>(decl.fullPackageName, name)) { return impl }
    }
    if (let Some(file) <- decl.curFile && let Some(pkg) <- file.curPackage) {
        for (file in pkg.files) {
            for (candidate in file.decls) {
                if (candidate.identifier.Val() == name && IsArkTSInterfaceImpl(candidate)) {
                    return candidate as ClassDecl
                }
            }
        }
    }
    return None
}

public func IsArkTSReferenceDecl(decl: Decl): Bool {
    return decl.TestAttr(Attribute.ARKTS_CLASS_WRAPPER) || IsArkTSPreparedInterface(decl)
}

public func ArkTSClassifyType(ty: Option<Ty>, imports!: Option<SemaImportManager> = None,
    allowNestedOptional!: Bool = false): ArkTSTypeDesc {
    if (!Ty.IsTyCorrect(ty)) { return ArkTSTypeDesc() }
    let t = ty.getOrThrow()
    let scalar = ArkTSScalarName(t)
    if (!scalar.isEmpty()) { return ArkTSTypeDesc(kind: ArkTSTypeKind.SCALAR, scalar: scalar) }
    let optional = t.IsCoreOptionType()
    if ((optional || (t.IsStructArray() && Ty.GetDeclPtrOfTy(t)?.fullPackageName == "std.core")) && t.typeArgs.size == 1) {
        let inner = ArkTSClassifyType(t.typeArgs[0], imports: imports, allowNestedOptional: allowNestedOptional)
        if (inner.kind == ArkTSTypeKind.UNSUPPORTED ||
            (optional && inner.kind == ArkTSTypeKind.OPTIONAL && !allowNestedOptional) ||
            (!optional && ArkTSTypeDescContainsInterfaceReference(inner))) { return ArkTSTypeDesc() }
        return ArkTSTypeDesc(if (optional) { ArkTSTypeKind.OPTIONAL } else { ArkTSTypeKind.ARRAY_COPY }, [inner])
    }
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(t)) {
        if (IsArkTSReferenceDecl(decl)) {
            let desc = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
            desc.reference = decl
            if (let Some(impl) <- ArkTSInterfaceImpl(decl, imports)) { desc.referenceImpl = impl }
            return desc
        }
        if (decl is EnumDecl && decl.TestAttr(Attribute.ARKTS_LOWERED)) {
            let desc = ArkTSTypeDesc(kind: ArkTSTypeKind.ENUM)
            desc.reference = decl
            return desc
        }
    }
    if (t.IsTuple() && t.typeArgs.size >= 2) {
        let desc = ArkTSTypeDesc(kind: ArkTSTypeKind.TUPLE)
        for (arg in t.typeArgs) {
            let child = ArkTSClassifyType(arg, imports: imports, allowNestedOptional: allowNestedOptional)
            if (child.kind == ArkTSTypeKind.UNSUPPORTED || ArkTSTypeDescContainsInterfaceReference(child)) {
                return ArkTSTypeDesc()
            }
            desc.elements.add(child)
        }
        return desc
    }
    return ArkTSTypeDesc()
}

public func ArkTSJoin(parts: ArrayList<String>, separator: String): String {
    return String.join(parts.toArray(), delimiter: separator)
}

public func ArkTSTypeDescName(desc: ArkTSTypeDesc,
    reference!: (ArkTSTypeDesc) -> String = { d => d.reference?.identifier.Val() ?? "" }): String {
    if (desc.kind == ArkTSTypeKind.SCALAR) { return desc.scalar }
    if (desc.kind == ArkTSTypeKind.REFERENCE || desc.kind == ArkTSTypeKind.ENUM) { return reference(desc) }
    if (desc.kind == ArkTSTypeKind.TUPLE) {
        let names = ArrayList<String>()
        for (child in desc.elements) { names.add(ArkTSTypeDescName(child, reference: reference)) }
        return "(" + ArkTSJoin(names, ", ") + ")"
    }
    if ((desc.kind == ArkTSTypeKind.OPTIONAL || desc.kind == ArkTSTypeKind.ARRAY_COPY) && desc.elements.size == 1) {
        let name = if (desc.kind == ArkTSTypeKind.OPTIONAL) { "Option" } else { "Array" }
        return name + "<" + ArkTSTypeDescName(desc.elements[0], reference: reference) + ">"
    }
    return ""
}

public func ArkTSTypeDescGeneratable(desc: ArkTSTypeDesc, allowNestedOptional!: Bool = false): Bool {
    let kind = desc.kind
    if (kind == ArkTSTypeKind.SCALAR) { return scalars.contains(desc.scalar) }
    if (kind == ArkTSTypeKind.REFERENCE) {
        if (let Some(decl) <- desc.reference) {
            return if (IsArkTSPreparedInterface(decl)) { desc.referenceImpl.isSome() }
                else { decl.TestAttr(Attribute.ARKTS_CLASS_WRAPPER) }
        }
        return false
    }
    if (kind == ArkTSTypeKind.ENUM) {
        if (!(desc.reference?.TestAttr(Attribute.ARKTS_LOWERED) ?? false) || desc.enumMembers.isEmpty()) {
            return false
        }
        for (member in desc.enumMembers) {
            if (member.kind == ArkTSEnumValueKind.PAYLOAD && (member.payload.size != 1 ||
                !ArkTSTypeDescGeneratable(member.payload[0], allowNestedOptional: allowNestedOptional))) { return false }
        }
        return true
    }
    if (kind == ArkTSTypeKind.OPTIONAL || kind == ArkTSTypeKind.ARRAY_COPY) {
        if (desc.elements.size != 1 || (kind == ArkTSTypeKind.OPTIONAL && !allowNestedOptional &&
            desc.elements[0].kind == ArkTSTypeKind.OPTIONAL)) { return false }
    } else if (kind != ArkTSTypeKind.TUPLE || desc.elements.size < 2) { return false }
    for (child in desc.elements) {
        if (!ArkTSTypeDescGeneratable(child, allowNestedOptional: allowNestedOptional)) { return false }
    }
    return true
}

private func FindLeaf(desc: ArkTSTypeDesc, accept: (ArkTSTypeDesc) -> Bool, leaf!: Option<ArkTSTypeKind> = None): Option<ArkTSTypeDesc> {
    if (accept(desc)) { return desc }
    if (leaf == desc.kind) { return None }
    for (child in desc.elements) {
        if (let Some(found) <- FindLeaf(child, accept, leaf: leaf)) { return found }
    }
    for (member in desc.enumMembers) {
        for (child in member.payload) {
            if (let Some(found) <- FindLeaf(child, accept, leaf: leaf)) { return found }
        }
    }
    return None
}

public func ArkTSTypeDescContainsNothing(desc: ArkTSTypeDesc): Bool {
    return FindLeaf(desc, { d => d.kind == ArkTSTypeKind.SCALAR && d.scalar == "Nothing" }, leaf: ArkTSTypeKind.SCALAR).isSome()
}

public func ArkTSTypeDescContainsReference(desc: ArkTSTypeDesc): Bool {
    return FindLeaf(desc, { d => d.kind == ArkTSTypeKind.REFERENCE || d.kind == ArkTSTypeKind.ENUM }).isSome()
}

public func ArkTSTypeDescContainsInterfaceReference(desc: ArkTSTypeDesc): Bool {
    return FindLeaf(desc, { d =>
        if (let Some(refDecl) <- d.reference) {
            return d.kind == ArkTSTypeKind.REFERENCE && IsArkTSPreparedInterface(refDecl)
        }
        return false
    }, leaf: ArkTSTypeKind.REFERENCE).isSome()
}

public func ArkTSTypeDescImportedEnumName(desc: ArkTSTypeDesc): String {
    let leaf = FindLeaf(desc, { d => d.kind == ArkTSTypeKind.ENUM && d.enumMembers.isEmpty() &&
        (d.reference?.TestAttr(Attribute.IMPORTED) ?? false) })
    return leaf?.reference?.identifier.Val() ?? ""
}

// Preserve unknown discriminants so a descriptor received from a caller can be rejected.
public struct ArkTSTypeKind <: Equatable<ArkTSTypeKind> {
    public let value: Int64
    public init(value: Int64) { this.value = value }
    public operator func ==(other: ArkTSTypeKind): Bool { value == other.value }
    public operator func !=(other: ArkTSTypeKind): Bool { value != other.value }
    public static let UNSUPPORTED = ArkTSTypeKind(0)
    public static let SCALAR = ArkTSTypeKind(1)
    public static let OPTIONAL = ArkTSTypeKind(2)
    public static let ARRAY_COPY = ArkTSTypeKind(3)
    public static let TUPLE = ArkTSTypeKind(4)
    public static let REFERENCE = ArkTSTypeKind(5)
    public static let ENUM = ArkTSTypeKind(6)
}

public class ArkTSEnumMember {
    public let name: String
    public let kind: ArkTSEnumValueKind
    public let value: String
    public let payload = ArrayList<ArkTSTypeDesc>()

    public init(name: String, kind: ArkTSEnumValueKind, value: String) {
        this.name = name
        this.kind = kind
        this.value = value
    }
}

public class ArkTSTypeDesc {
    public var kind: ArkTSTypeKind
    public var scalar: String
    public let elements = ArrayList<ArkTSTypeDesc>()
    public var reference: Option<Decl> = None
    public var referenceImpl: Option<Decl> = None
    public let enumMembers = ArrayList<ArkTSEnumMember>()

    public init(kind!: ArkTSTypeKind = ArkTSTypeKind.UNSUPPORTED, scalar!: String = "") {
        this.kind = kind
        this.scalar = scalar
    }

    public init(kind: ArkTSTypeKind, children: Array<ArkTSTypeDesc>) {
        this.kind = kind
        this.scalar = ""
        elements.add(all: children)
    }
}
