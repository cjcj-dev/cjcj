package cjcj::frontend

import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.CjoTypeManager
import cjcj::parse.IsArkTSInteropAnnotationEnabled
import cjcj::sema.NativeFFI.ArkTS.AddArkTSInteropImports
import cjcj::sema.TypeManager as SemaTypeManager
import std.collection.ArrayList

// Adapts the semantic operations used by modules without a modules -> sema dependency.
public class TypeManager <: CjoTypeManager {
    private let impl: SemaTypeManager

    public init() {
        impl = SemaTypeManager()
    }

    init(impl: SemaTypeManager) {
        this.impl = impl
    }

    public func AsFaithfulSemaTypeManager(): SemaTypeManager { return impl }

    public func ReleasePostSemaCaches(): Unit { impl.ReleasePostSemaCaches() }

    public func NewWriterTypes(): CjoTypeManager { return TypeManager() }

    public func AddArkTSImports(pkgs: ArrayList<Package>, opts: OptionBaseGlobalOptions, diag: BasicDiagnosticEngine,
        sources: Option<SourceManager>, resolvable: (String) -> Bool): Unit {
        AddArkTSInteropImports(pkgs, IsArkTSInteropAnnotationEnabled(opts), diag, sources, resolvable)
    }

    public func GetInvalidTy(): InvalidTy {
        return SemaTypeManager.GetInvalidTy()
    }

    public func GetCStringTy(): CStringTy {
        return SemaTypeManager.GetCStringTy()
    }

    public func GetPrimitiveTy(kind: TypeKind): PrimitiveTy {
        return SemaTypeManager.GetPrimitiveTy(kind)
    }

    public func GetGenericsTy(gpd: GenericParamDecl): GenericsTy {
        return impl.GetGenericsTy(gpd)
    }

    public func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        return impl.GetEnumTy(ed, typeArgs: typeArgs)
    }

    public func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy {
        return impl.GetStructTy(sd, typeArgs)
    }

    public func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool): TupleTy {
        return impl.GetTupleTy(typeArgs, isClosureTy: isClosureTy)
    }

    public func GetFunctionTy(paramTys: Array<Ty>, retTy: Ty, cfg!: FuncTyConfig): FuncTy {
        return impl.GetFunctionTy(paramTys, retTy, cfg: cfg)
    }

    public func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy {
        return impl.GetArrayTy(elemTy, dims)
    }

    public func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy {
        return impl.GetVArrayTy(elemTy, size)
    }

    public func GetPointerTy(elemTy: Ty): PointerTy {
        return impl.GetPointerTy(elemTy)
    }

    public func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        return impl.GetClassTy(cd, typeArgs)
    }

    public func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy {
        return impl.GetClassThisTy(cd, typeArgs)
    }

    public func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy {
        return impl.GetInterfaceTy(id, typeArgs)
    }

    public func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy {
        return impl.GetTypeAliasTy(tad, typeArgs)
    }

    public func ObtainsAliasType(node: Option<Node>): Option<Ty> {
        return impl.ObtainsAliasType(node)
    }

    public func SubstituteTypeAliasInTy(ty: Ty): Ty {
        return impl.SubstituteTypeAliasInTy(ty)
    }

    public func PairIsOverrideOrImpl(child: Decl, parent: Decl): Bool {
        return impl.PairIsOverrideOrImpl(child, parent)
    }

    public func GetExtendDeclByMember(member: Decl, baseTy: Ty): Option<ExtendDecl> {
        return impl.GetExtendDeclByMember(member, baseTy)
    }

    public func Clear(): Unit {
        impl.Clear()
    }

    public func ClearMapCache(): Unit {
        impl.ClearMapCache()
    }
}
