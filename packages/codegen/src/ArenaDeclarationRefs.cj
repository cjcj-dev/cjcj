package cjcj::codegen

import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import std.collection.*

extend ArenaCGDeclarations {
    prop interner: ChirTypeInterner {
        get() {
            if (let Some(pool) <- localTypes) { return pool }
            return pkg.typeArena
        }
    }

    public func TypeAt(id: ChirTypeId): ArenaTypeRef { ArenaTypeRef(this, id) }

    func OptionalType(id: ChirTypeId): Option<ArenaTypeRef> {
        if (id == ARENA_INVALID_ID) { return None }
        return TypeAt(id)
    }

    func TypeList(span: ArenaSpan): ArrayList<ArenaTypeRef> {
        ArrayList<ArenaTypeRef>(Int64(span.len), { i => TypeAt(types.DeclarationIdAt(span, UInt32(i))) })
    }

    public func FunctionReference(id: FuncId, name: StrId, signature: ChirTypeId): ArenaFunction {
        ArenaFunction(this, id, name, signature)
    }

    public func FunctionReference(id: FuncId, name: StrId): ArenaFunction {
        FunctionReference(id, name, ARENA_INVALID_ID)
    }

    public func FunctionReference(id: FuncId): ArenaFunction { FunctionReference(id, ARENA_INVALID_ID) }

    func OptionalFunction(id: FuncId): Option<ArenaFunction> {
        if (id == ARENA_INVALID_ID) { return None }
        return FunctionReference(id)
    }

    func GlobalReference(id: GlobalId, name: StrId, ty: ChirTypeId): ArenaGlobal {
        ArenaGlobal(this, id, name, ty)
    }

    func Definition(id: DefId): Option<ArenaDefinition> {
        if (id == ARENA_INVALID_ID) { return None }
        return ArenaDefinition(this, id)
    }

    func VirtualMethodOffset(callee: ArenaFunction, name: String): UInt64 {
        let owner = callee.GetParentCustomTypeDef().getOrThrow()
        let methods = VirtualMethods(owner.id, owner.row.typeId)
        for (i in 0..methods.len) {
            let method = VirtualMethodAt(methods, i)
            if (method.implementation == callee.id && Name(method.name) == name) { return UInt64(i) }
        }
        throw IllegalStateException("missing virtual method offset for ${callee.GetIdentifier()} (${name})")
    }

    func GetName(): String { pkg.name }
    func GetPackageInitFunc(): Option<ArenaFunction> { OptionalFunction(pkg.initFunc) }
    func GetPackageLiteralInitFunc(): Option<ArenaFunction> { OptionalFunction(pkg.literalInit) }

    func GetGlobalFunctions(): ArrayList<ArenaFunction> {
        let result = ArrayList<ArenaFunction>()
        for (id in 0..pkg.typeArena.FunctionCount() where types.ReadFunction(id).name != ARENA_INVALID_ID) {
            result.add(FunctionReference(id))
        }
        return result
    }

    func GetGlobalVars(): ArrayList<ArenaGlobal> {
        let result = ArrayList<ArenaGlobal>()
        for (id in 0..pkg.typeArena.GlobalCount() where types.ReadGlobal(id).name != ARENA_INVALID_ID) {
            result.add(GlobalReference(id, ARENA_INVALID_ID, ARENA_INVALID_ID))
        }
        return result
    }

    func GetGlobalVarsWithInit(): ArrayList<ArenaGlobal> {
        GetGlobalVars().filter({ gv => gv.row.initializerKind != 0 })
    }

    func GetAllCustomTypeDef(): ArrayList<ArenaDefinition> {
        let result = ArrayList<ArenaDefinition>()
        for (id in 0..pkg.typeArena.DefinitionCount() where types.ReadDefinition(id).name != ARENA_INVALID_ID) {
            result.add(ArenaDefinition(this, id))
        }
        return result
    }

    private func Definitions(kind: CustomDefKind, imported!: Bool = false): ArrayList<ArenaDefinition> {
        GetAllCustomTypeDef().filter({ def =>
            def.row.kind == UInt8(CustomDefKindIndex(kind)) && def.TestAttr(Attribute.IMPORTED) == imported
        })
    }

    func GetClasses(): ArrayList<ArenaDefinition> { Definitions(CustomDefKind.TYPE_CLASS) }
    func GetStructs(): ArrayList<ArenaDefinition> { Definitions(CustomDefKind.TYPE_STRUCT) }
    func GetEnums(): ArrayList<ArenaDefinition> { Definitions(CustomDefKind.TYPE_ENUM) }
    func GetImportedEnums(): ArrayList<ArenaDefinition> { Definitions(CustomDefKind.TYPE_ENUM, imported: true) }
    func GetExtends(): ArrayList<ArenaDefinition> { Definitions(CustomDefKind.TYPE_EXTEND) }
}

// Imported declarations can share a row while their operands have distinct
// linker names and specialized signatures. Include the name in module keys.
public abstract class ArenaSymbol <: Hashable & Equatable<ArenaSymbol> {
    let decls: ArenaCGDeclarations
    public let id: UInt32
    let name: StrId
    let operandType: ChirTypeId

    protected init(decls: ArenaCGDeclarations, id: UInt32, name: StrId, operandType: ChirTypeId) {
        this.decls = decls
        this.id = id
        this.name = name
        this.operandType = operandType
    }

    public operator func ==(other: ArenaSymbol): Bool {
        id == other.id && name == other.name && (this is ArenaFunction) == (other is ArenaFunction)
    }
    public func hashCode(): Int64 { (Int64(id) << 32) | Int64(name) }
    public func GetIdentifier(): String { decls.Name(name) }
    public func GetIdentifierWithoutPrefix(): String {
        let symbol = GetIdentifier()
        return if (symbol.isEmpty()) { symbol } else { symbol[1..] }
    }
    public func GetType(): Option<ArenaTypeRef>
    public func GetSrcCodeIdentifier(): String
    public func GetPackageName(): String
    public func GetRawMangledName(): String
    public func GetParentCustomTypeDef(): Option<ArenaDefinition>
    public func GetDebugLocation(): DebugLocation
    public func GetLinkTypeInfo(): BasicLinkage
    public func TestAttr(attr: Attribute): Bool
    public func GetAttributeInfo(): AttributeInfo
}

public class ArenaFunction <: ArenaSymbol {
    init(decls: ArenaCGDeclarations, id: FuncId, name: StrId, signature: ChirTypeId) {
        super(decls, id, if (name == ARENA_INVALID_ID) { decls.types.ReadFunction(id).name } else { name }, signature)
    }

    prop row: FuncSlot {
        get() {
            var fn = decls.types.ReadFunction(id)
            if (name != fn.name) {
                if (operandType != ARENA_INVALID_ID) { fn.signature = operandType }
                fn.sourceSignature = ARENA_INVALID_ID
                fn.defined = false
            }
            return fn
        }
    }

    public func GetType(): Option<ArenaTypeRef> { decls.OptionalType(row.signature) }
    public func GetFuncType(): Option<ArenaTypeRef> { GetType() }
    public func GetOverrideSrcFuncType(): Option<ArenaTypeRef> { decls.OptionalType(row.sourceSignature) }
    public func GetSrcCodeIdentifier(): String { decls.Name(row.sourceName) }
    public func GetPackageName(): String { decls.Name(row.packageName) }
    public func GetRawMangledName(): String { decls.Name(row.linkageName) }
    public func GetParentCustomTypeDef(): Option<ArenaDefinition> { decls.Definition(row.owner) }
    public func GetDebugLocation(): DebugLocation { decls.pkg.FunctionLocation(id) }
    public func GetLinkTypeInfo(): BasicLinkage { decls.pkg.FunctionLinkTypeInfo(id) }
    public func TestAttr(attr: Attribute): Bool { ArenaDeclAttr(row.attrBits, row.attrHigh, attr) }
    public func GetAttributeInfo(): AttributeInfo { AttributeInfo.FromWords(row.attrBits, row.attrHigh) }
    func GetGenericTypeParams(): ArrayList<ArenaTypeRef> { decls.TypeList(decls.pkg.typeArena.FunctionGenericParams(id, name)) }
    func GetOriginalGenericTypeParams(): ArrayList<ArenaTypeRef> {
        if (GetFuncKind() == FuncKind.LAMBDA) { return decls.TypeList(decls.pkg.FunctionOriginalGenerics(id)) }
        return GetGenericTypeParams()
    }
    func GetReturnType(): Option<ArenaTypeRef> { GetFuncType().map({ ty => ty.GetReturnType() }) }
    func GetGenericDecl(): Option<ArenaFunction> { decls.OptionalFunction(row.genericDecl) }
    func GetParentCustomTypeOrExtendedType(): Option<ArenaTypeRef> {
        let def = GetParentCustomTypeDef() ?? return None
        return def.GetType()
    }
    func GetOuterDeclaredOrExtendedDef(): Option<ArenaDefinition> {
        let parent = GetParentCustomTypeDef() ?? return None
        if (!parent.IsExtend()) { return parent }
        let ty = parent.GetExtendedType() ?? return None
        return decls.Definition(ty.row.defId)
    }
    func IsStructMethod(): Bool { GetOuterDeclaredOrExtendedDef().map({ def => def.IsStruct() }) ?? false }
    func IsConstructor(): Bool {
        let kind = GetFuncKind()
        return !TestAttr(Attribute.STATIC) && (kind == FuncKind.CLASS_CONSTRUCTOR ||
            kind == FuncKind.STRUCT_CONSTRUCTOR || kind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR ||
            kind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)
    }
    func IsCFunc(): Bool { GetFuncType().map({ ty => ty.IsCFunc() }) ?? false }
    func IsLambda(): Bool { GetFuncKind() == FuncKind.LAMBDA }
    func GetFuncKind(): FuncKind { CHIRFuncKindFromIndex(Int64(row.kind)) }
    func GetWrappedRawMethod(): Option<ArenaFunction> {
        decls.pkg.WrappedRawMethod(id).map({ fn => decls.FunctionReference(fn) })
    }
    func IsPureAbstract(): Bool { TestAttr(Attribute.ABSTRACT) && !row.defined }
    func IsMemberFunc(): Bool { row.owner != ARENA_INVALID_ID }
    func IsCFFIWrapper(): Bool { row.isCFFIWrapper }
    func IsInExtend(): Bool { GetParentCustomTypeDef().map({ def => def.IsExtend() }) ?? false }
}

public class ArenaGlobal <: ArenaSymbol & Equatable<ArenaGlobal> {
    init(decls: ArenaCGDeclarations, id: GlobalId, name: StrId, ty: ChirTypeId) {
        super(decls, id, if (name == ARENA_INVALID_ID) { decls.types.ReadGlobal(id).name } else { name }, ty)
    }

    public operator func ==(other: ArenaGlobal): Bool { id == other.id && name == other.name }
    prop row: GlobalSlot {
        get() {
            var gv = decls.types.ReadGlobal(id)
            if (name != gv.name && operandType != ARENA_INVALID_ID) { gv.typeId = operandType }
            return gv
        }
    }

    public func GetType(): Option<ArenaTypeRef> { decls.OptionalType(row.typeId) }
    public func GetSrcCodeIdentifier(): String { decls.Name(row.sourceName) }
    public func GetPackageName(): String { decls.Name(row.packageName) }
    public func GetRawMangledName(): String { decls.Name(row.linkageName) }
    public func GetParentCustomTypeDef(): Option<ArenaDefinition> { decls.Definition(row.owner) }
    public func GetDebugLocation(): DebugLocation { decls.pkg.GlobalLocation(id) }
    public func GetLinkTypeInfo(): BasicLinkage { decls.pkg.GlobalLinkTypeInfo(id) }
    public func TestAttr(attr: Attribute): Bool { ArenaDeclAttr(row.attrBits, row.attrHigh, attr) }
    public func GetAttributeInfo(): AttributeInfo { AttributeInfo.FromWords(row.attrBits, row.attrHigh) }
    func IsGlobalVarWithInitializer(): Bool { row.initializerKind != 0 }
    func GetInitializer(): Option<ConstSlot> {
        if (row.initializerKind != 1) { return None }
        return decls.pkg.typeArena.ReadConstant(row.initializer)
    }
    func GetInitFunc(): Option<ArenaFunction> {
        if (row.initializerKind != 2) { return None }
        return decls.FunctionReference(row.initializer)
    }
}

public struct ArenaField {
    let decls: ArenaCGDeclarations
    let id: UInt32
    let row: ArenaMemberSlot
    init(decls: ArenaCGDeclarations, id: UInt32) {
        this.decls = decls
        this.id = id
        row = decls.types.ReadMember(id)
    }
    prop name: String { get() { decls.Name(row.name) } }
    prop ty: ArenaTypeRef { get() { decls.TypeAt(row.typeId) } }
    prop attributeInfo: AttributeInfo { get() { AttributeInfo.FromWords(row.attrBits, row.attrHigh) } }
    prop rawMangledName: String { get() { decls.Name(row.linkageName) } }
    prop loc: DebugLocation { get() { decls.pkg.MemberLocation(id) } }
    prop outerDef: Option<ArenaDefinition> { get() { decls.Definition(row.owner) } }
    prop factory: String { get() { decls.pkg.MemberAnnotationFactory(id) } }
    func TestAttr(attr: Attribute): Bool { ArenaDeclAttr(row.attrBits, row.attrHigh, attr) }
}

public struct ArenaCtor {
    let name: String
    let funcType: Option<ArenaTypeRef>
    let mangledName: String
    init(decls: ArenaCGDeclarations, row: ArenaEnumConstructorSlot, signature: ChirTypeId) {
        name = decls.Name(row.name)
        mangledName = decls.Name(row.mangledName)
        funcType = decls.OptionalType(signature)
    }
}

public struct ArenaDefinition <: Hashable & Equatable<ArenaDefinition> {
    let decls: ArenaCGDeclarations
    public let id: DefId
    public init(decls: ArenaCGDeclarations, id: DefId) {
        this.decls = decls
        this.id = id
    }
    prop row: DefSlot { get() { decls.types.ReadDefinition(id) } }
    public operator func ==(other: ArenaDefinition): Bool { id == other.id }
    public func hashCode(): Int64 { Int64(id) }
    public func GetIdentifier(): String { decls.Name(row.name) }
    public func GetIdentifierWithoutPrefix(): String {
        let name = GetIdentifier()
        return if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
    }
    func GetSrcCodeIdentifier(): String { decls.Name(row.sourceName) }
    func GetPackageName(): String { decls.Name(row.packageName) }
    func GetDebugLocation(): DebugLocation { decls.pkg.DefinitionLocation(id) }
    func GetType(): Option<ArenaTypeRef> { if (IsExtend()) { GetExtendedType() } else { decls.OptionalType(row.typeId) } }
    func GetExtendedType(): Option<ArenaTypeRef> { decls.OptionalType(row.extendedType) }
    func GetGenericDecl(): Option<ArenaDefinition> { decls.Definition(row.genericDecl) }
    func GetGenericTypeParams(): ArrayList<ArenaTypeRef> { decls.TypeList(row.genericParams) }
    func GetSuperClassTy(): Option<ArenaTypeRef> { decls.OptionalType(row.superClass) }
    func GetImplementedInterfaceTys(): ArrayList<ArenaTypeRef> {
        decls.DirectInterfaces(id).map({ ty => decls.TypeAt(ty) })
    }
    func GetSuperTypesInCurDef(): ArrayList<ArenaTypeRef> {
        let result = GetImplementedInterfaceTys()
        if (let Some(parent) <- GetSuperClassTy()) { result.add(parent, at: 0) }
        return result
    }
    func GetExtends(): ArrayList<ArenaDefinition> {
        ArrayList<ArenaDefinition>(decls.types.ExtendsOf(id).map({ ext => ArenaDefinition(decls, ext) }))
    }
    func GetMethods(): ArrayList<ArenaFunction> {
        let span = row.methods
        return ArrayList<ArenaFunction>(Int64(span.len), { i =>
            decls.FunctionReference(decls.types.DeclarationIdAt(span, UInt32(i)))
        })
    }
    func GetStaticMemberVars(): ArrayList<ArenaGlobal> {
        let span = row.staticMembers
        return ArrayList<ArenaGlobal>(Int64(span.len), { i =>
            decls.GlobalReference(decls.types.DeclarationIdAt(span, UInt32(i)), ARENA_INVALID_ID, ARENA_INVALID_ID)
        })
    }
    func GetCtors(): ArrayList<ArenaCtor> {
        let ctors = row.constructors
        return ArrayList<ArenaCtor>(Int64(ctors.len), { i =>
            let ctor = decls.ConstructorAt(ctors, UInt32(i))
            ArenaCtor(decls, ctor, ctor.signature)
        })
    }
    func GetDirectInstanceVar(index: Int64): ArenaField {
        ArenaField(decls, decls.types.DeclarationIdAt(row.members, UInt32(index)))
    }
    func GetDirectInstanceVars(): ArrayList<ArenaField> {
        ArrayList<ArenaField>(Int64(row.members.len), { i => GetDirectInstanceVar(i) })
    }
    func GetAllInstanceVars(): ArrayList<ArenaField> {
        let result = ArrayList<ArenaField>()
        if (let Some(parent) <- GetSuperClassTy()) { result.add(all: parent.GetClassDef().GetAllInstanceVars()) }
        result.add(all: GetDirectInstanceVars())
        return result
    }
    func GetInstanceVar(index: Int64): ArenaField { GetAllInstanceVars()[index] }
    func GetAllInstanceVarNum(): Int64 {
        var count = GetDirectInstanceVarNum()
        var parent = GetSuperClassDef()
        while (let Some(def) <- parent) {
            count += def.GetDirectInstanceVarNum()
            parent = def.GetSuperClassDef()
        }
        return count
    }
    func GetDirectInstanceVarNum(): Int64 { Int64(row.members.len) }
    func IsAllCtorsTrivial(): Bool {
        let ctors = row.constructors
        for (i in 0..ctors.len) {
            if (decls.TypeRow(decls.ConstructorAt(ctors, i).signature).argLen != 1) { return false }
        }
        return true
    }
    func TestAttr(attr: Attribute): Bool { ArenaDeclAttr(row.attrBits, row.attrHigh, attr) }
    func GetAttributeInfo(): AttributeInfo { AttributeInfo.FromWords(row.attrBits, row.attrHigh) }
    func GetCustomKind(): CustomDefKind {
        [CustomDefKind.TYPE_STRUCT, CustomDefKind.TYPE_ENUM, CustomDefKind.TYPE_CLASS,
            CustomDefKind.TYPE_EXTEND][Int64(row.kind)]
    }
    func GetFinalizer(): Option<ArenaFunction> {
        for (method in GetMethods() where method.GetFuncKind() == FuncKind.FINALIZER) { return method }
        return None
    }
    func CanBeInherited(): Bool { IsInterface() || TestAttr(Attribute.VIRTUAL) || TestAttr(Attribute.ABSTRACT) }
    func GetSuperClassDef(): Option<ArenaDefinition> { GetSuperClassTy().map({ ty => ty.GetClassDef() }) }
    func IsGenericDef(): Bool { row.genericParams.len != 0 }
    func IsClassLike(): Bool { row.kind == 2 }
    func IsClass(): Bool { IsClassLike() && !row.isInterface }
    func IsInterface(): Bool { row.isInterface }
    func IsStruct(): Bool { row.kind == 0 }
    func IsEnum(): Bool { row.kind == 1 }
    func IsExtend(): Bool { row.kind == 3 }
    func AsClassDef(): Option<ArenaDefinition> { if (IsClassLike()) { Some(this) } else { None } }
    func AsExtendDef(): Option<ArenaDefinition> { if (IsExtend()) { Some(this) } else { None } }
}

func ArenaDefinitionMatches(def: ArenaDefinition, packageName: String, source: String): Bool {
    (def.GetGenericDecl() ?? def).GetPackageName() == packageName && def.GetSrcCodeIdentifier() == source
}

func ArenaConstructorReturnsReceiver(fn: ArenaFunction): Bool {
    let kind = fn.GetFuncKind()
    let isStaticInit = (kind == FuncKind.CLASS_CONSTRUCTOR || kind == FuncKind.STRUCT_CONSTRUCTOR) &&
        fn.GetSrcCodeIdentifier() == "static.init"
    return !isStaticInit && !fn.TestAttr(Attribute.STATIC) && !fn.TestAttr(Attribute.FOREIGN) &&
        (kind == FuncKind.CLASS_CONSTRUCTOR || kind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR)
}
