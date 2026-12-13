package cjcj::chir

import std.collection.*

private class DeclarationAllocations {
    let structs = ArrayList<StructDef>()
    let classes = ArrayList<ClassDef>()
    let enums = ArrayList<EnumDef>()
    let extendsList = ArrayList<ExtendDef>()
}

public class CHIRBuilder {
    // Pass workers use the shared type interner. The context denies mutable
    // package access for the duration of their callbacks.
    public let context: CHIRContext
    var bodyMethods: Option<BodyMethodIndex> = None
    private let functionWorker: Bool
    private var allocations: Option<DeclarationAllocations>

    public init(context: CHIRContext, functionWorker!: Bool = false) {
        this.context = context
        this.functionWorker = functionWorker
        allocations = if (functionWorker) { None } else { Some(DeclarationAllocations()) }
    }

    private func RequirePackageOwner(): Unit {
        if (functionWorker) { throw IllegalStateException("function worker cannot mutate package definitions") }
    }

    public func GetChirContext(): CHIRContext {
        return context
    }

    public func GetStructType(packageName: String, name: String,
        genericType!: ArrayList<String> = ArrayList<String>()): Option<StructType> {
        return context.GetStructType(packageName, name, genericType: genericType)
    }

    public func GetZeroSizedTy(): VArrayType {
        return context.GetVArrayTy(context.GetInt8Ty(), 0u64)
    }

    public func CreatePackage(name: String): Package {
        RequirePackageOwner()
        let pkg = Package(name)
        context.SetCurPackage(pkg)
        return pkg
    }

    public func CreateStructDef(packageName: String, identifier: String): StructDef {
        RequirePackageOwner()
        let def = StructDef(packageName, "_" + identifier)
        allocations.getOrThrow().structs.add(def)
        return def
    }

    public func CreateClassDef(packageName: String, identifier: String, isClass!: Bool = true): ClassDef {
        RequirePackageOwner()
        let chirIdentifier = if (identifier.startsWith("$")) { identifier } else { "_" + identifier }
        let def = ClassDef(packageName, chirIdentifier, isClass: isClass)
        allocations.getOrThrow().classes.add(def)
        return def
    }

    public func CreateClassDef(packageName: String, identifier: String, srcCodeIdentifier: String,
        isClass!: Bool = true): ClassDef {
        RequirePackageOwner()
        let chirIdentifier = if (identifier.startsWith("$")) { identifier } else { "_" + identifier }
        let def = ClassDef(packageName, chirIdentifier, srcCodeIdentifier, isClass: isClass)
        allocations.getOrThrow().classes.add(def)
        return def
    }

    public func CreateEnumDef(packageName: String, identifier: String): EnumDef {
        RequirePackageOwner()
        let def = EnumDef(packageName, "_" + identifier)
        allocations.getOrThrow().enums.add(def)
        return def
    }

    public func CreateExtendDef(packageName: String, identifier: String): ExtendDef {
        RequirePackageOwner()
        let def = ExtendDef(packageName, "_" + identifier)
        allocations.getOrThrow().extendsList.add(def)
        return def
    }

    public func CreateStruct(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isImported: Bool): StructDef {
        RequirePackageOwner()
        let def = StructDef(packageName, "@" + mangledName, srcCodeIdentifier)
        allocations.getOrThrow().structs.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedStruct(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddStruct(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateClass(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isClass: Bool, isImported: Bool): ClassDef {
        RequirePackageOwner()
        let def = ClassDef(packageName, "@" + mangledName, srcCodeIdentifier, isClass: isClass)
        allocations.getOrThrow().classes.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedClass(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddClass(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateEnum(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isImported: Bool, isNonExhaustive: Bool): EnumDef {
        RequirePackageOwner()
        let def = EnumDef(packageName, "@" + mangledName, srcCodeIdentifier)
        def.SetNonExhaustive(isNonExhaustive)
        allocations.getOrThrow().enums.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedEnum(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddEnum(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateExtend(loc: DebugLocation, mangledName: String, packageName: String,
        isImported: Bool, genericParams: ArrayList<GenericType>): ExtendDef {
        RequirePackageOwner()
        let def = ExtendDef(packageName, "@" + mangledName)
        for (genericParam in genericParams) {
            def.AddGenericTypeParam(genericParam)
        }
        allocations.getOrThrow().extendsList.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedExtend(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddExtend(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateFunction(funcType: FuncType, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = "",
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()): Function {
        let fn = Function(funcType, GLOBAL_VALUE_PREFIX + identifier, srcCodeIdentifier, rawMangledName, packageName,
            genericTypeParams: genericTypeParams)
        if (!functionWorker) {
            if (let Some(pkg) <- context.GetCurPackage()) { pkg.AddGlobalFunc(fn) }
        }
        return fn
    }

    public func CreateGlobalVar(ty: Type, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = ""): GlobalVar {
        let globalVar = GlobalVar(ty, GLOBAL_VALUE_PREFIX + identifier, srcCodeIdentifier, rawMangledName, packageName)
        if (!functionWorker) {
            context.GetCurPackage().getOrThrow().AddGlobalVar(globalVar)
        }
        return globalVar
    }

    public func CreateParameter(ty: Type, loc: DebugLocation, ownerFunc: Function): Parameter {
        let param = Parameter(ty, "%${ownerFunc.GenerateLocalId()}", Some(ownerFunc))
        param.EnableAttr(Attribute.READONLY)
        param.SetDebugLocation(loc)
        return param
    }

    public func UpdateTypeInCorePackage(): Unit {
        RequirePackageOwner()
        context.SetObjectTy(context.SearchObjectTyInPackage())
        context.SetAnyTy(context.SearchAnyTyInPackage())
    }

    func WithReplacementAllocations(replace: () -> Bool): Bool {
        RequirePackageOwner()
        let previous = allocations
        var committed = false
        try {
            allocations = Some(DeclarationAllocations())
            committed = replace()
            return committed
        } finally {
            if (!committed) {
                allocations = previous
            }
        }
    }

    public func MergeAllocatedInstance(): Unit {
        RequirePackageOwner()
        let lists = allocations.getOrThrow()
        if (!lists.structs.isEmpty()) {
            context.GetAllocatedStructs().add(all: lists.structs)
            lists.structs.clear()
        }
        if (!lists.classes.isEmpty()) {
            context.GetAllocatedClasses().add(all: lists.classes)
            lists.classes.clear()
        }
        if (!lists.enums.isEmpty()) {
            context.GetAllocatedEnums().add(all: lists.enums)
            lists.enums.clear()
        }
        if (!lists.extendsList.isEmpty()) {
            context.GetAllocatedExtends().add(all: lists.extendsList)
            lists.extendsList.clear()
        }
    }

    public func CreateLiteralValue<T>(literal: T, resultTy: Type): T where T <: LiteralValue {
        literal.SetType(resultTy)
        return literal
    }

    // Official CHIRBuilder::WithModal (CHIRBuilder.h:45-48 @63bf237b).
    public func WithModal(ty: Type, modal: ModalInfo): Type {
        return context.WithModal(ty, modal)
    }
}
