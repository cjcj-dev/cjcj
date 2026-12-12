package cjcj::modules

import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::option.GlobalOptions
import std.collection.ArrayList

// Diagnostics belong to the compilation that requested the import or export.
public interface CjoDiagnostics {
    func AsBasicDiagnosticEngine(): DiagnosticEngine
    func GetSourceManager(): SourceManager
    func GetErrorCount(): UInt64
    func Diagnose(category: DiagCategory, position: Position, message: String): Unit
    func DiagnoseWithoutLocation(category: DiagCategory, message: String): Unit
    func DiagnoseRefactor(kind: DiagKindRefactor, position: Position,
        arguments!: Array<String>): Unit
}

// Readers share the compilation's canonical types. Each writer owns a fresh
// cache so temporary serialization types have the lifetime of that export.
public interface CjoTypeManager {
    func NewWriterTypes(): CjoTypeManager
    func AddArkTSImports(pkgs: ArrayList<Package>, opts: GlobalOptions, diag: DiagnosticEngine,
        sources: Option<SourceManager>, resolvable: (String) -> Bool): Unit
    func GetInvalidTy(): InvalidTy
    func GetCStringTy(): CStringTy
    func GetPrimitiveTy(kind: TypeKind): PrimitiveTy
    func GetGenericsTy(gpd: GenericParamDecl): GenericsTy
    func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty>): EnumTy
    func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy
    func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool): TupleTy
    func GetFunctionTy(paramTys: Array<Ty>, retTy: Ty, cfg!: FuncTyConfig): FuncTy
    func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy
    func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy
    func GetPointerTy(elemTy: Ty): PointerTy
    func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy
    func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy
    func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy
    func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy
    func ObtainsAliasType(node: Option<Node>): Option<Ty>
    func SubstituteTypeAliasInTy(ty: Ty): Ty
    func PairIsOverrideOrImpl(child: Decl, parent: Decl): Bool
    func GetExtendDeclByMember(member: Decl, baseTy: Ty): Option<ExtendDecl>
    func Clear(): Unit
    func ClearMapCache(): Unit
}
