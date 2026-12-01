package cjcj::codegen

import std.collection.HashMap
import cjcj::chir.*

// ABI and layout helpers still consume the canonical CHIR declaration and
// Type objects. Resolve session IDs here, before module workers start.
class ArenaCodeGenSymbols {
    let pkg: ChirArenaPackage
    private let types = HashMap<ChirTypeId, Type>()
    private let functionReferences = HashMap<UInt64, Function>()
    private let globalReferences = HashMap<UInt64, GlobalVar>()

    init(pkg: ChirArenaPackage, legacy: Package) {
        this.pkg = pkg
        for (fn in legacy.GetGlobalFunctionsRef()) { BindFunction(fn) }
        for (global in legacy.GetGlobalVarsRef()) { BindGlobal(global) }
        for (fn in legacy.GetGlobalFuncsWithBody()) {
            BindGroup(fn.GetBody().getOrThrow())
        }
    }

    func TypeAt(id: ChirTypeId): Type { types.get(id).getOrThrow() }
    func OptionalType(id: ChirTypeId): Option<Type> {
        if (id == ARENA_INVALID_ID) { return None }
        return Some(TypeAt(id))
    }

    func FunctionAt(id: FuncId): Function {
        return FunctionReference(id, pkg.typeArena.ReadFunction(id).name)
    }

    func FunctionReference(id: FuncId, name: StrId): Function {
        return functionReferences.get(ReferenceKey(id, name)).getOrThrow()
    }

    func GlobalReference(id: GlobalId, name: StrId): GlobalVar {
        return globalReferences.get(ReferenceKey(id, name)).getOrThrow()
    }

    // The declaration table coalesces imported declarations by raw mangled
    // name. A reference can still have its own linker name, as with a modal
    // specialization of a standard-library method.
    private func ReferenceKey(id: UInt32, name: StrId): UInt64 {
        return (UInt64(id) << 32) | UInt64(name)
    }

    private func ReferenceName(value: Value): StrId {
        let name = value.GetIdentifier()
        if (name.isEmpty()) { return ARENA_INVALID_ID }
        return pkg.typeArena.strings.Intern(name)
    }

    private func BindType(ty: Type): Unit {
        let id = pkg.typeArena.ImportType(ty)
        if (types.contains(id)) { return }
        types[id] = ty
        for (arg in ty.GetTypeArgsRef()) { BindType(arg) }
    }

    private func BindFunction(fn: Function): Unit {
        let id = pkg.typeArena.ImportFunctionDecl(fn)
        let key = ReferenceKey(id, ReferenceName(fn))
        if (let Some(existing) <- functionReferences.get(key) && (existing.IsFuncWithBody() || !fn.IsFuncWithBody())) {
            return
        }
        functionReferences[key] = fn
        if (let Some(ty) <- fn.GetType()) { BindType(ty) }
        for (param in fn.GetParams()) { BindParameter(param) }
        if (let Some(result) <- fn.GetReturnValue()) { BindValue(result) }
    }

    private func BindGlobal(global: GlobalVar): Unit {
        let id = pkg.typeArena.ImportGlobal(global)
        let key = ReferenceKey(id, ReferenceName(global))
        if (globalReferences.contains(key)) { return }
        globalReferences[key] = global
        if (let Some(ty) <- global.GetType()) { BindType(ty) }
    }

    private func BindParameter(param: Parameter): Unit {
        if (let Some(ty) <- param.GetType()) { BindType(ty) }
        if (let Some(helper) <- param.paramDftValFunc) { BindValue(helper) }
    }

    private func BindValue(value: Value): Unit {
        if (let Some(ty) <- value.GetType()) { BindType(ty) }
        if (let Some(fn) <- value.AsFunction()) { BindFunction(fn) }
        if (let Some(global) <- (value as GlobalVar)) { BindGlobal(global) }
    }

    private func BindGroup(group: BlockGroup): Unit {
        for (block in group.GetBlocksRef()) {
            for (ty in block.GetExceptions()) { BindType(ty) }
            for (expr in block.GetExpressionsRef()) {
                for (i in 0..expr.GetNumOfNonSuccessorOperands()) { BindValue(expr.GetOperand(i)) }
                if (let Some(ty) <- expr.GetResultType()) { BindType(ty) }
                BindPayload(expr)
                if (let Some(children) <- expr.GetBlockGroupsOrNone()) {
                    for (child in children) { BindGroup(child) }
                }
            }
        }
    }

    private func BindPayload(expr: Expression): Unit {
        match (expr) {
            case allocation: AllocateBase => BindType(allocation.GetType())
            case allocation: RawArrayAllocateBase => BindType(allocation.GetElementType())
            case test: InstanceOf => BindType(test.GetType())
            case rtti: GetRTTIStatic => BindType(rtti.GetRTTIType())
            case call: FuncCall =>
                for (ty in call.GetInstantiatedTypeArgs()) { BindType(ty) }
                if (let Some(ty) <- call.GetThisType()) { BindType(ty) }
            case call: FuncCallWithException =>
                for (ty in call.GetInstantiatedTypeArgs()) { BindType(ty) }
                if (let Some(ty) <- call.GetThisType()) { BindType(ty) }
            case intrinsic: Intrinsic =>
                for (ty in intrinsic.GetInstantiatedTypeArgs()) { BindType(ty) }
            case intrinsic: TryIntrinsic =>
                for (ty in intrinsic.GetInstantiatedTypeArgs()) { BindType(ty) }
            case inst: GetInstantiateValue =>
                for (ty in inst.GetInstantiateTypesRef()) { BindType(ty) }
            case launch: SpawnBase =>
                if (let Some(fn) <- launch.GetExecuteClosure()) { BindFunction(fn) }
            case lambda: Lambda =>
                if (let Some(ty) <- lambda.GetFuncType()) { BindType(ty) }
                for (ty in lambda.GetGenericTypeParams()) { BindType(ty) }
                for (param in lambda.GetParams()) { BindParameter(param) }
                if (let Some(result) <- lambda.GetReturnValue()) { BindValue(result) }
            case _ => ()
        }
    }
}
