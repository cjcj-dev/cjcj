package cjcj::chir

import std.collection.*
import std.sort.sort
import cjcj::ast.{ASTMode, Ty as AstTy, TypeKind as AstTypeKind, Node as AstNode, Decl as AstDecl,
    ClassTy as AstClassTy, InterfaceTy as AstInterfaceTy, StructTy as AstStructTy, EnumTy as AstEnumTy,
    FuncTy as AstFuncTy, GenericsTy as AstGenericsTy, ArrayTy as AstArrayTy, VArrayTy as AstVArrayTy}

// Phase one reserves nominal definitions before translating signatures. A
// worker only reads its parent's cache and owns every provisional result.
public class ArenaCHIRType {
    public let types: ChirTypeInterner
    private let localSlots: Bool
    private let parent: Option<ArenaCHIRType>
    private let translated = HashMap<Int64, ChirTypeId>()
    private let nominals = HashMap<Int64, DefId>()
    private let filledBounds = HashSet<Int64>()

    public init(types: ChirTypeInterner, localSlots!: Bool = false) {
        this.types = types
        this.localSlots = localSlots
        parent = None
    }

    private init(pool: ArenaLocalInternPool, base: ArenaCHIRType) {
        types = pool
        localSlots = base.localSlots
        parent = Some(base)
    }

    public func Fork(workerPool: ArenaLocalInternPool): ArenaCHIRType {
        ArenaRequire(refEq(types, workerPool.types), "worker must read the declaration arena")
        return ArenaCHIRType(workerPool, this)
    }

    public func MergeFrom(worker: ArenaCHIRType, maps: ProvisionalIdMaps): Unit {
        ArenaRequire(refEq(this, worker.parent.getOrThrow()), "unrelated translation cache")
        for ((key, id) in worker.translated) { translated[key] = ArenaRemapId(id, maps.typeMap) }
    }

    public func SetGlobalNominalCache(decl: AstDecl, def: DefId): Unit {
        ArenaRequire(parent.isNone(), "worker cannot register nominal declarations")
        nominals[decl.objectId] = def
    }

    public func GetGlobalNominalCache(decl: AstDecl): DefId {
        if (let Some(base) <- parent) { return base.GetGlobalNominalCache(decl) }
        return nominals.get(decl.objectId) ??
            throw IllegalStateException("unregistered nominal declaration: ${decl.identifier.Val()}")
    }

    private func Cached(ty: AstTy): Option<ChirTypeId> {
        if (let Some(id) <- translated.get(ty.objectId)) { return id }
        if (let Some(base) <- parent) { return base.translated.get(ty.objectId) }
        return None
    }

    // Publish the generic binder first so F-bounds can refer back to it.
    public func FillGenericArgType(ty: AstGenericsTy): Unit {
        if (let Some(base) <- parent) {
            ArenaRequire(base.filledBounds.contains(ty.objectId), "worker generic bounds were not prepared")
            return
        }
        let id = Cached(ty) ?? throw IllegalStateException("generic AST type has not been translated")
        let bounds = Array<ChirTypeId>(ty.upperBounds.size, { i =>
            let upper = ty.upperBounds[i]
            ArenaRequire(!upper.IsGeneric(), "generic upper bound must be resolved before translation")
            let bound = TranslateType(upper)
            if (IsValueType(types, StripAllRefs(types, bound))) {
                throw IllegalArgumentException("generic upper bound cannot be a value type")
            }
            bound
        })
        sort(bounds, by: { left: ChirTypeId, right: ChirTypeId =>
            ArenaTypeName(types, left).compare(ArenaTypeName(types, right))
        }, stable: true)
        types.SetGenericBounds(id, bounds)
        filledBounds.add(ty.objectId)
    }

    public func TranslateType(node: AstNode): ChirTypeId {
        let ty = node.GetTy() ?? throw IllegalStateException("AST to CHIR requires a resolved Sema type")
        TranslateResolvedType(node, ty)
    }

    public func TranslateResolvedType(node: AstNode, ty: AstTy): ChirTypeId {
        if (localSlots) { TranslateType(ty, node.resolvedMode) } else { TranslateType(ty) }
    }

    public func TranslateType(ty: AstTy, mode: ASTMode): ChirTypeId {
        let base = TranslateType(ty)
        let modal = UInt8(ASTModal2CHIRModal(mode).HashIndex())
        if (modal == 0) { base } else { types.WithModal(base, modal) }
    }

    public func TranslateType(ty: AstTy): ChirTypeId {
        if (let Some(id) <- Cached(ty)) { return id }
        let id = match (ty.kind) {
            case AstTypeKind.TYPE_UNIT => types.GetUnitTy()
            case AstTypeKind.TYPE_INT8 => types.GetInt8Ty()
            case AstTypeKind.TYPE_INT16 => types.GetInt16Ty()
            case AstTypeKind.TYPE_INT32 => types.GetInt32Ty()
            case AstTypeKind.TYPE_INT64 => types.GetInt64Ty()
            case AstTypeKind.TYPE_INT_NATIVE => types.GetIntNativeTy()
            case AstTypeKind.TYPE_IDEAL_INT => types.GetInt64Ty()
            case AstTypeKind.TYPE_UINT8 => types.GetUInt8Ty()
            case AstTypeKind.TYPE_UINT16 => types.GetUInt16Ty()
            case AstTypeKind.TYPE_UINT32 => types.GetUInt32Ty()
            case AstTypeKind.TYPE_UINT64 => types.GetUInt64Ty()
            case AstTypeKind.TYPE_UINT_NATIVE => types.GetUIntNativeTy()
            case AstTypeKind.TYPE_FLOAT16 => types.GetFloat16Ty()
            case AstTypeKind.TYPE_FLOAT32 => types.GetFloat32Ty()
            case AstTypeKind.TYPE_FLOAT64 => types.GetFloat64Ty()
            case AstTypeKind.TYPE_IDEAL_FLOAT => types.GetFloat64Ty()
            case AstTypeKind.TYPE_RUNE => types.GetRuneTy()
            case AstTypeKind.TYPE_BOOLEAN => types.GetBoolTy()
            case AstTypeKind.TYPE_NOTHING => types.GetNothingTy()
            case AstTypeKind.TYPE_CSTRING => types.GetCStringTy()
            case AstTypeKind.TYPE_TUPLE => types.GetTupleTy(TranslateArgs(ty))
            case AstTypeKind.TYPE_FUNC => TranslateFunc((ty as AstFuncTy).getOrThrow())
            case AstTypeKind.TYPE_CLASS | AstTypeKind.TYPE_INTERFACE | AstTypeKind.TYPE_STRUCT |
                AstTypeKind.TYPE_ENUM => TranslateNominal(ty)
            case AstTypeKind.TYPE_ARRAY =>
                types.GetRefTy(types.GetRawArrayTy(Element(ty), (ty as AstArrayTy).getOrThrow().dims))
            case AstTypeKind.TYPE_VARRAY =>
                let size = (ty as AstVArrayTy).getOrThrow().size
                if (size < 0) { throw IllegalArgumentException("VArray AST type has negative size") }
                types.GetVArrayTy(Element(ty), UInt64(size))
            case AstTypeKind.TYPE_POINTER => types.GetCPointerTy(Element(ty))
            case AstTypeKind.TYPE_GENERICS =>
                let generic = (ty as AstGenericsTy).getOrThrow()
                let decl = generic.decl ?? throw IllegalStateException("generic type has no declaration")
                ArenaRequire(!decl.mangledName.isEmpty(), "generic declaration has no mangled name")
                types.InternGenericType(decl.mangledName, generic.name)
            case _ => throw IllegalArgumentException("unsupported AST type for CHIR: ${ty.String()}")
        }
        translated[ty.objectId] = id
        return id
    }

    private func Element(ty: AstTy): ChirTypeId {
        if (ty.typeArgs.isEmpty()) { throw IllegalArgumentException("missing element type") }
        return TranslateType(ty.typeArgs[0])
    }

    private func TranslateArgs(ty: AstTy): Array<ChirTypeId> {
        Array<ChirTypeId>(ty.typeArgs.size, { i => TranslateType(ty.typeArgs[i]) })
    }

    private func TranslateNominal(ty: AstTy): ChirTypeId {
        // The nominal cache is keyed by the declaration on the resolved type.
        // GetDeclPtrOfTy would redirect it to a CJMP specific implementation.
        let decl: AstDecl = match (ty) {
            case value: AstClassTy => value.declPtr ?? throw IllegalStateException("ClassTy has no declPtr")
            case value: AstInterfaceTy => value.declPtr ?? throw IllegalStateException("InterfaceTy has no declPtr")
            case value: AstStructTy => value.declPtr ?? throw IllegalStateException("StructTy has no declPtr")
            case value: AstEnumTy => value.declPtr ?? throw IllegalStateException("EnumTy has no declPtr")
            case _ => throw IllegalArgumentException("expected nominal AST type")
        }
        let def = GetGlobalNominalCache(decl)
        let kind = types.ReadDefinition(def).kind
        let args = TranslateArgs(ty)
        match (ty.kind) {
            case AstTypeKind.TYPE_STRUCT =>
                ArenaRequire(kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_STRUCT)), "expected struct")
                types.GetStructTy(def, args)
            case AstTypeKind.TYPE_ENUM =>
                ArenaRequire(kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM)), "expected enum")
                types.GetEnumTy(def, args)
            case _ =>
                ArenaRequire(kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS)), "expected class or interface")
                types.GetRefTy(types.GetClassTy(def, args))
        }
    }

    private func TranslateFunc(fn: AstFuncTy): ChirTypeId {
        let ret = if (localSlots) { TranslateType(fn.retTy, fn.retMode) } else { TranslateType(fn.retTy) }
        let params = Array<ChirTypeId>(fn.paramTys.size, { i =>
            let ty = fn.paramTys[i]
            let id = if (localSlots) { TranslateType(ty, fn.ParamMode(i)) } else { TranslateType(ty) }
            if (fn.IsCFunc() && IsVArray(types, id)) { types.GetRefTy(id) } else { id }
        })
        return types.GetFuncTy(params, ret, isCFunc: fn.IsCFunc(), hasVarArg: fn.hasVariableLenArg)
    }
}
