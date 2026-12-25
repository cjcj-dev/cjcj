package cjcj::modules

import cjcj::ast.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, Position, SourceManager}
import cjcj::option.GlobalOptions
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class FreestandingCoreTestServices <: CjoDiagnostics & CjoTypeManager {
    private func unexpected(): Nothing { throw IllegalStateException("unexpected CJO service call") }
    public func GetErrorCount(): UInt64 { return 0 }
    public func AsBasicDiagnosticEngine(): DiagnosticEngine { unexpected() }
    public func GetSourceManager(): SourceManager { unexpected() }
    public func Diagnose(_: DiagCategory, _: Position, _: String): Unit { unexpected() }
    public func DiagnoseWithoutLocation(_: DiagCategory, _: String): Unit { unexpected() }
    public func DiagnoseRefactor(_: DiagKindRefactor, _: Position, arguments!: Array<String>): Unit {
        let _ = arguments
        unexpected()
    }
    public func NewWriterTypes(): CjoTypeManager { unexpected() }
    public func AddArkTSImports(_: ArrayList<Package>, _: GlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit { unexpected() }
    public func GetInvalidTy(): InvalidTy { return InvalidTy() }
    public func GetCStringTy(): CStringTy { return CStringTy() }
    public func GetPrimitiveTy(kind: TypeKind): PrimitiveTy { return PrimitiveTy(kind) }
    public func GetGenericsTy(gpd: GenericParamDecl): GenericsTy { return GenericsTy(gpd.identifier.Val(), gpd) }
    public func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        return EnumTy(ed.identifier.Val(), ed, typeArgs)
    }
    public func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy {
        return StructTy(sd.identifier.Val(), sd, typeArgs)
    }
    public func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool): TupleTy {
        return TupleTy(typeArgs, isClosureTy: isClosureTy)
    }
    public func GetFunctionTy(params: Array<Ty>, ret: Ty, cfg!: FuncTyConfig): FuncTy {
        return FuncTy(params, ret, cfg: cfg)
    }
    public func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy { return ArrayTy(elemTy, dims) }
    public func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy { return VArrayTy(elemTy, size) }
    public func GetPointerTy(elemTy: Ty): PointerTy { return PointerTy(elemTy) }
    public func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        return ClassTy(cd.identifier.Val(), cd, typeArgs)
    }
    public func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy {
        return ClassThisTy(cd.identifier.Val(), cd, typeArgs)
    }
    public func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy {
        return InterfaceTy(id.identifier.Val(), id, typeArgs)
    }
    public func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy {
        return TypeAliasTy(tad.identifier.Val(), tad, typeArgs)
    }
    public func ObtainsAliasType(_: Option<Node>): Option<Ty> { return None }
    public func SubstituteTypeAliasInTy(ty: Ty): Ty { return ty }
    public func PairIsOverrideOrImpl(_: Decl, _: Decl): Bool { unexpected() }
    public func GetExtendDeclByMember(_: Decl, _: Ty): Option<ExtendDecl> { unexpected() }
    public func Clear(): Unit {}
    public func ClearMapCache(): Unit {}
}

@Test
public class FreestandingCoreTest {
    @TestCase
    public func freestandingCoreRegistersExtendMethodsAndGenericParamsInExportMap(): Unit {
        let services = FreestandingCoreTestServices()
        let opts = GlobalOptions()
        opts.freestanding = true
        opts.implicitPrelude = false
        let im = ImportManager(services, services, opts)
        im.PrepareFreestandingCorePackage(opts, ArrayList<Package>())

        let exportMap = im.exportIdDeclMaps.get("std.core").getOrThrow()

        // Every synthesized CPointer<T> and CString extend intrinsic must be present in
        // exportIdDeclMaps["std.core"] so cross-package .cjo deserialization (@Frozen bodies
        // in -O2 builds) resolves intrinsic call targets instead of leaving target = None.
        let requiredExportIds = [
            "_CNatXPG_6isNullHv",
            "_CNatXPG_9isNotNullHv",
            "_CNatXPG_12toUIntNativeHv",
            "_CNatXPG_4readHv",
            "_CNatXPG_4readHl",
            "_CNatXPG_5writeHG_",
            "_CNatXPG_5writeHlG_",
            "_CNatXPG_plHl",
            "_CNatXPG_miHl",
            "_CNatXk8getCharsHv",
            "_CNatXk6isNullHv",
            "_CNatXk9isNotNullHv",
            "_CNat8CPointerE.G0.T",
            "_CNat8CPointerIG_E.G0.T",
            "_CNat6sizeOfIG_Hv.G0.T"
        ]
        for (exportId in requiredExportIds) {
            let found = exportMap.get(exportId)
            @Expect(found.isSome())
        }
        let toUIntNative = exportMap.get("_CNatXPG_12toUIntNativeHv").getOrThrow()
        @Expect(toUIntNative.identifier.Val(), "toUIntNative")
        @Expect(toUIntNative.TestAttr(AstAttribute.INTRINSIC))
    }
}
