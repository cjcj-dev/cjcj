package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.DiagnosticEngine
import cjcj::option.{GlobalOptions, OptimizationFlag, OptimizationLevel, OutputMode}
import std.collection.{ArrayList, HashSet}

@Test
class ArenaScalarReplacementTest {
    private func Class(ir: OptIR, name: String, fields: Array<ChirTypeId>): (DefId, ChirTypeId) {
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, name, source: name)
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        for (i in 0..fields.size) { ir.Field(def, "field" + i.toString(), fields[i]) }
        return (def, ty)
    }

    private func Subclass(ir: OptIR, base: ChirTypeId, name: String, fields: Array<ChirTypeId>): ChirTypeId {
        let (def, ty) = Class(ir, name, fields)
        var row = ir.types.ReadDefinition(def)
        row.superClass = base
        ir.types.SetDefinition(def, row)
        return ty
    }

    private func GenericClass(ir: OptIR, name: String, params: Array<ChirTypeId>, fields: Array<ChirTypeId>,
        base!: ChirTypeId = ARENA_INVALID_ID): DefId {
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, name, source: name)
        ir.SetNominalType(def, ir.types.GetClassTy(def, params))
        var row = ir.types.ReadDefinition(def)
        row.genericParams = ir.types.StoreDeclarationIds(params)
        row.superClass = base
        ir.types.SetDefinition(def, row)
        for (i in 0..fields.size) { ir.Field(def, "field" + i.toString(), fields[i]) }
        return def
    }

    private func ImportedObject(ir: OptIR): ChirTypeId {
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Object", source: "Object")
        let ty = ir.types.GetClassTy(def, [])
        var row = ir.types.ReadDefinition(def)
        row.typeId = ty
        row.attrBits = ArenaAttr(Attribute.IMPORTED)
        ir.types.SetDefinition(def, row)
        return ty
    }

    private func SetSuper(ir: OptIR, def: DefId, base: ChirTypeId): Unit {
        var row = ir.types.ReadDefinition(def)
        row.superClass = base
        ir.types.SetDefinition(def, row)
    }

    private func AddFinalizer(ir: OptIR, def: DefId): Unit {
        let finalize = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "finalize")
        finalize.SetFuncKind(FuncKind.FINALIZER)
        finalize.SetOwner(def)
        ir.types.AddDefMethod(def, finalize.id)
    }

    // The shape inlined constructors leave: allocate, view as Object, register,
    // and cast the registered reference back before writing any field.
    private func RegisteredAllocation(ir: OptIR, name: String, object: ChirTypeId, ty: ChirTypeId): OptFn {
        let int = ir.types.GetInt64Ty()
        let caller = ir.Declare(ir.types.GetFuncTy([int], int), name)
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let self = Registered(ir, entry, object, ty, slot)
        entry.emit.CreateStoreElementRef(caller.Param(0), self, [0], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(int, self, [0], entry.id)))
        return caller
    }

    private func Registered(ir: OptIR, entry: OptBlock, object: ChirTypeId, ty: ChirTypeId, slot: IrVal): IrVal {
        let objectRef = ir.types.GetRefTy(object)
        let view = entry.emit.CreateClassStaticCast(objectRef, slot, entry.id)
        let registered = entry.emit.CreateIntrinsic(objectRef, IntrinsicKind.REGISTER_FINALIZER, [view], [], entry.id)
        return entry.emit.CreateClassStaticCast(ir.types.GetRefTy(ty), registered, entry.id)
    }

    private func Def(caller: OptFn, value: IrVal): ExprId { caller.emit.DefExpr(value) }

    private func Exprs(caller: OptFn, kind: ExprKind): Array<ExprId> {
        let found = ArrayList<ExprId>()
        let body = caller.body
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr) && ArenaKind(body, expr) == kind) {
            found.add(expr)
        }
        return found.toArray()
    }

    private func CheckUnchanged(caller: OptFn): Unit {
        caller.Verify()
        let epoch = caller.body.MutationEpoch()
        @Expect(ArenaScalarReplacement.Run(caller.body), 0)
        caller.Verify()
        @Expect(caller.body.MutationEpoch(), epoch)
    }

    @TestCase
    func ClassFieldsUseLatestStoresAndDeleteAllocation(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, ty) = Class(ir, "Record", [int, int])
        let caller = ir.Declare(ir.types.GetFuncTy([int, int], int), "update")
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let debug = entry.Debug(ir.types.GetUnitTy(), slot, "record")
        let firstStore = entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
        let ptr = entry.emit.CreateGetElementRef(ir.types.GetRefTy(int), slot, [0], entry.id)
        let before = entry.Load(int, ptr)
        let copy = entry.emit.CreateStoreElementRef(before, slot, [1], entry.id)
        let update = entry.Store(caller.Param(1), ptr)
        let after = entry.emit.CreateField(int, slot, [0], entry.id)
        let saved = entry.emit.CreateField(int, slot, [1], entry.id)
        let sum = entry.Binary(ExprKind.ADD, int, saved, after)
        entry.Exit(value: Some(sum))
        ir.Finish()
        caller.Verify()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(slot.id), ArenaEscapeState.NoEscape)
        let erased = [slot, debug, firstStore, ptr, before, copy, update, after, saved].map({ v => Def(caller, v) })

        let changed = ArenaScalarReplacement.Run(caller.body)
        caller.Verify()
        @Assert(changed, 1)
        for (expr in erased) { @Expect(caller.body.IsDeleted(expr)) }
        @Expect(caller.body.Operand(Def(caller, sum), 0), caller.Param(0).id)
        @Expect(caller.body.Operand(Def(caller, sum), 1), caller.Param(1).id)
    }

    @TestCase
    func BoxPayloadSupportsValueAndAddressUnboxing(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let caller = ir.Declare(ir.types.GetFuncTy([int, int], int), "box")
        let entry = caller.Group().Block()
        let boxed = entry.emit.CreateBox(ir.types.GetBoxTy(int), caller.Param(0), entry.id)
        let before = entry.emit.CreateUnBoxToValue(int, boxed, entry.id)
        let ptr = entry.emit.CreateUnBoxToRef(ir.types.GetRefTy(int), boxed, entry.id)
        let update = entry.Store(caller.Param(1), ptr)
        let after = entry.Load(int, ptr)
        let again = entry.emit.CreateUnBoxToValue(int, boxed, entry.id)
        let add = entry.Binary(ExprKind.ADD, int, before, after)
        let result = entry.Binary(ExprKind.ADD, int, add, again)
        entry.Exit(value: Some(result))
        let pkg = ir.Finish()
        caller.Verify()
        let erased = [boxed, before, ptr, update, after, again].map({ v => Def(caller, v) })

        let changed = ArenaScalarReplacement.RunOnPackage(pkg)
        caller.Verify()
        @Assert(changed, 1)
        for (expr in erased) { @Expect(caller.body.IsDeleted(expr)) }
        @Expect(caller.body.Operand(Def(caller, add), 0), caller.Param(0).id)
        @Expect(caller.body.Operand(Def(caller, add), 1), caller.Param(1).id)
        @Expect(caller.body.Operand(Def(caller, result), 1), caller.Param(1).id)
    }

    @TestCase
    func NestedStructFieldFollowsUniqueGoto(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let def = ir.Nominal(CustomDefKind.TYPE_STRUCT, ir.pkg.name, "Record")
        let ty = ir.types.GetStructTy(def, [])
        ir.SetNominalType(def, ty)
        ir.Field(def, "pair", ir.types.GetTupleTy([int, int]))
        let caller = ir.Declare(ir.types.GetFuncTy([int], int), "linear")
        let root = caller.Group()
        let entry = root.Block()
        let next = root.Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let store = entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0, 1], entry.id)
        entry.Jump(next)
        let read = next.emit.CreateField(int, slot, [0, 1], next.id)
        let exit = next.Exit(value: Some(read))
        ir.Finish()
        caller.Verify()
        let erased = [slot, store, read].map({ v => Def(caller, v) })

        let changed = ArenaScalarReplacement.Run(caller.body)
        caller.Verify()
        @Assert(changed, 1)
        for (expr in erased) { @Expect(caller.body.IsDeleted(expr)) }
        @Expect(caller.body.Operand(exit, 0), caller.Param(0).id)
    }

    @TestCase
    func ClosureEnvironmentAfterInlining(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let signature = ir.types.GetFuncTy([], int)
        let caller = ir.Declare(ir.types.GetFuncTy([int], int), "capture")
        let entry = caller.Group().Block()
        let nested = caller.Group()
        let closure = nested.Block()
        let lambda = entry.emit.CreateLambda(signature, signature, nested.id, entry.id, identifier: "_captured")
        let sum = closure.Binary(ExprKind.ADD, int, caller.Param(0), closure.Int(int, 1))
        closure.Exit(value: Some(sum))
        let result = entry.emit.CreateApply(int, lambda, ArenaCallContext(), entry.id)
        entry.Exit(value: Some(result))
        let pkg = ir.Finish()
        caller.Verify()

        ArenaClosureConversion.RunOnPackage(pkg, opts: GlobalOptions())
        caller.Verify()
        let allocations = Exprs(caller, ExprKind.ALLOCATE)
        @Assert(allocations.size, 1)
        let env = allocations[0]
        let ty = ArenaPayloadType(caller.body, env)
        let def = ir.types.ReadDefinition(ir.types.ReadType(ty).defId)
        @Expect(def.members.len, 1u32)
        let call = Exprs(caller, ExprKind.APPLY)
        @Assert(call.size, 1)
        let callee = caller.body.ReadValue(caller.body.Operand(call[0], 0)).meta
        let policy = ArenaInlinePolicy(optimizationLevel: OptimizationLevel.O2, alwaysInline: [callee])
        ArenaFunctionInline(pkg, policy: policy).RunOnPackage()
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.APPLY).size, 0)
        @Expect(!caller.body.IsDeleted(env))
        let value = caller.body.ReadExpr(env).result
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(value), ArenaEscapeState.NoEscape)

        let changed = ArenaScalarReplacement.RunOnPackage(pkg, jobs: 2)
        caller.Verify()
        @Assert(changed, 1)
        @Expect(caller.body.IsDeleted(env))
        @Expect(Exprs(caller, ExprKind.GET_ELEMENT_REF).size, 0)
        let adds = Exprs(caller, ExprKind.ADD)
        @Assert(adds.size, 1)
        @Expect(caller.body.Operand(adds[0], 0), caller.Param(0).id)
    }

    @TestCase
    func PassManagerHonorsSroaSelection(): Unit {
        let cases: Array<(OptimizationLevel, Option<Bool>, Bool)> = [(OptimizationLevel.O0, None, false),
            (OptimizationLevel.O0, Some(true), true), (OptimizationLevel.O2, None, true),
            (OptimizationLevel.O2, Some(false), false)]
        for ((level, selection, expected) in cases) {
            let ir = OptIR("scalar")
            let int = ir.types.GetInt64Ty()
            let (_, ty) = Class(ir, "Node", [int])
            let caller = ir.Declare(ir.types.GetFuncTy([int], int), "pipeline")
            caller.EnableAttr(Attribute.PUBLIC)
            let entry = caller.Group().Block()
            let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
            entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
            entry.Exit(value: Some(entry.emit.CreateField(int, slot, [0], entry.id)))
            let pkg = ir.Finish()
            caller.Verify()

            let options = GlobalOptions()
            options.outputMode = OutputMode.STATIC_LIB
            options.SetOptimizationLevel(level)
            if (let Some(enable) <- selection) {
                if (enable) { options.SelectCHIROpt(OptimizationFlag.SROA_OPT) }
                else { options.DeselectCHIROpt(OptimizationFlag.SROA_OPT) }
            }
            let passes = ChirPassManager(pkg, options, DiagnosticEngine(), 1, { _ => () })
            let result = passes.Run(HashSet<String>(), { _, _, _ => true })
            caller.Verify()
            @Assert(result.isSome())
            @Assert(pkg.GetBody(caller.id).isSome())
            @Expect(Exprs(caller, ExprKind.ALLOCATE).size, if (expected) { 0 } else { 1 })
        }
    }

    @TestCase
    func ReturnedPublishedAndOpaqueCallAllocationsStay(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let (_, ty) = Class(ir, "Node", [int])
        let ref = ir.types.GetRefTy(ty)
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let opaque = ir.Declare(ir.types.GetFuncTy([ref], unit), "opaque")
        let caller = ir.Declare(ir.types.GetFuncTy([], ref), "escape")
        let entry = caller.Group().Block()
        let published = entry.Allocate(ref, ty)
        let passed = entry.Allocate(ref, ty)
        let returned = entry.Allocate(ref, ty)
        for (slot in [published, passed, returned]) {
            entry.emit.CreateStoreElementRef(entry.Int(int, 7), slot, [0], entry.id)
            entry.emit.CreateField(int, slot, [0], entry.id)
        }
        entry.Store(published, sink)
        entry.Apply(unit, opaque, args: [passed])
        entry.Exit(value: Some(returned))
        let pkg = ir.Finish()
        caller.Verify()
        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        @Expect(facts.EscapeState(caller.id, returned.id), ArenaEscapeState.ArgEscape)
        @Expect(facts.EscapeState(caller.id, published.id), ArenaEscapeState.GlobalEscape)
        @Expect(facts.EscapeState(caller.id, passed.id), ArenaEscapeState.GlobalEscape)

        @Expect(ArenaScalarReplacement.RunOnPackage(pkg), 0)
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 3)
        @Expect(Exprs(caller, ExprKind.FIELD).size, 3)
    }

    @TestCase
    func ProvenNoEscapeCallAndAddressStoreStillBlockScalarization(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let (_, ty) = Class(ir, "Node", [int])
        let ref = ir.types.GetRefTy(ty)
        let callee = ir.Declare(ir.types.GetFuncTy([ref], unit), "readOnly")
        callee.Group().Block().Exit()
        let intRef = ir.types.GetRefTy(int)
        let fieldCallee = ir.Declare(ir.types.GetFuncTy([intRef], unit), "readField")
        fieldCallee.Group().Block().Exit()
        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "unsafeUses")
        let entry = caller.Group().Block()
        let passed = entry.Allocate(ref, ty)
        let projected = entry.Allocate(ref, ty)
        let stored = entry.Allocate(ref, ty)
        let memory = entry.Allocate(ir.types.GetRefTy(ref), ref)
        let casted = entry.Allocate(ref, ty)
        entry.Apply(unit, callee, args: [passed])
        let addr = entry.emit.CreateGetElementRef(intRef, projected, [0], entry.id)
        entry.Apply(unit, fieldCallee, args: [addr])
        entry.Store(stored, memory)
        entry.emit.CreateCastToConcrete(ref, casted, entry.id)
        entry.Exit()
        let pkg = ir.Finish()
        callee.Verify()
        fieldCallee.Verify()
        caller.Verify()
        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        for (slot in [passed, projected, stored, casted]) {
            @Expect(facts.EscapeState(caller.id, slot.id), ArenaEscapeState.NoEscape)
        }

        @Expect(ArenaScalarReplacement.RunOnPackage(pkg), 0)
        callee.Verify()
        fieldCallee.Verify()
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 5)
    }

    @TestCase
    func InheritedFinalizerBlocksScalarization(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (base, baseTy) = Class(ir, "Finalizable", [int])
        let finalize = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "finalize")
        finalize.SetFuncKind(FuncKind.FINALIZER)
        finalize.SetOwner(base)
        ir.types.AddDefMethod(base, finalize.id)
        let (derived, ty) = Class(ir, "Derived", [])
        var row = ir.types.ReadDefinition(derived)
        row.superClass = baseTy
        ir.types.SetDefinition(derived, row)
        let caller = ir.Declare(ir.types.GetFuncTy([int], int), "finalizable")
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(int, slot, [0], entry.id)))
        ir.Finish()

        CheckUnchanged(caller)
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 1)
    }

    @TestCase
    func NoopRegistrationDoesNotBlockScalarization(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let object = ImportedObject(ir)
        let base = Subclass(ir, object, "Base", [int])
        let plain = RegisteredAllocation(ir, "plain", object, base)
        let derived = RegisteredAllocation(ir, "derived", object, Subclass(ir, base, "Derived", [int]))
        let pkg = ir.Finish()

        ArenaScalarReplacement.RunOnPackage(pkg, jobs: 2)
        for (caller in [plain, derived]) {
            caller.Verify()
            for (kind in [ExprKind.ALLOCATE, ExprKind.INTRINSIC, ExprKind.CLASS_STATIC_CAST, ExprKind.FIELD]) {
                @Expect(Exprs(caller, kind).size, 0)
            }
        }
    }

    @TestCase
    func ConcreteGenericFieldsUseTheirTypeArguments(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let bool = ir.types.GetBoolTy()
        let object = ImportedObject(ir)
        let a = ir.types.InternGenericType("A", "A")
        let b = ir.types.InternGenericType("B", "B")
        let t = ir.types.InternGenericType("T", "T")
        let pairDef = GenericClass(ir, "Pair", [a, b], [a, b], base: object)
        let boxDef = GenericClass(ir, "Box", [t], [t], base: object)
        // Sub<T> <: Pair<Int64, T> passes its own parameter to the superclass.
        let subDef = GenericClass(ir, "Sub", [t], [t], base: ir.types.GetClassTy(pairDef, [int, t]))
        let box = RegisteredAllocation(ir, "box", object, ir.types.GetClassTy(boxDef, [int]))
        let sub = ir.types.GetClassTy(subDef, [bool])
        let view = ir.types.GetClassTy(pairDef, [int, bool])
        let caller = ir.Declare(ir.types.GetFuncTy([int, bool], bool), "sub")
        let entry = caller.Group().Block()
        let self = Registered(ir, entry, object, sub, entry.Allocate(ir.types.GetRefTy(sub), sub))
        let base = entry.emit.CreateClassStaticCast(ir.types.GetRefTy(view), self, entry.id)
        entry.emit.CreateStoreElementRef(caller.Param(0), base, [0], entry.id)
        entry.emit.CreateStoreElementRef(caller.Param(1), base, [1], entry.id)
        entry.emit.CreateStoreElementRef(caller.Param(1), self, [2], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(bool, self, [1], entry.id)))
        let pkg = ir.Finish()

        ArenaScalarReplacement.RunOnPackage(pkg)
        for (fn in [box, caller]) {
            fn.Verify()
            for (kind in [ExprKind.ALLOCATE, ExprKind.INTRINSIC, ExprKind.CLASS_STATIC_CAST, ExprKind.FIELD]) {
                @Expect(Exprs(fn, kind).size, 0)
            }
        }
    }

    @TestCase
    func UnspecializedGenericAllocationStays(): Unit {
        let ir = OptIR("scalar")
        let t = ir.types.InternGenericType("T", "T")
        let u = ir.types.InternGenericType("U", "U")
        let ty = ir.types.GetClassTy(GenericClass(ir, "Box", [t], [t]), [u])
        let caller = ir.Declare(ir.types.GetFuncTy([u], u), "open", generics: [u])
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(u, slot, [0], entry.id)))
        ir.Finish()

        CheckUnchanged(caller)
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 1)
    }

    @TestCase
    func FinalizableAllocationsKeepTheirRegistration(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let object = ImportedObject(ir)
        let (own, ownTy) = Class(ir, "Own", [int])
        SetSuper(ir, own, object)
        AddFinalizer(ir, own)
        let inheritedTy = Subclass(ir, ownTy, "Inherited", [int])
        let t = ir.types.InternGenericType("T", "T")
        let generic = GenericClass(ir, "Generic", [t], [t], base: object)
        AddFinalizer(ir, generic)
        // The methods of an imported class are not known to be complete.
        let (hidden, hiddenTy) = Class(ir, "Hidden", [int])
        SetSuper(ir, hidden, object)
        var row = ir.types.ReadDefinition(hidden)
        row.attrBits = ArenaAttr(Attribute.IMPORTED)
        ir.types.SetDefinition(hidden, row)
        let importedBase = Subclass(ir, hiddenTy, "ImportedBase", [])
        let callers = [
            RegisteredAllocation(ir, "own", object, ownTy),
            RegisteredAllocation(ir, "inherited", object, inheritedTy),
            RegisteredAllocation(ir, "generic", object, ir.types.GetClassTy(generic, [int])),
            RegisteredAllocation(ir, "imported", object, hiddenTy),
            RegisteredAllocation(ir, "importedBase", object, importedBase)
        ]
        ir.Finish()

        for (caller in callers) {
            CheckUnchanged(caller)
            @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 1)
            @Expect(Exprs(caller, ExprKind.INTRINSIC).size, 1)
        }
    }

    @TestCase
    func UnknownReceiversKeepTheirRegistration(): Unit {
        let ir = OptIR("scalar")
        let object = ImportedObject(ir)
        let ty = Subclass(ir, object, "Open", [ir.types.GetInt64Ty()])
        let ref = ir.types.GetRefTy(ty)
        let caller = ir.Declare(ir.types.GetFuncTy([ref], ir.types.GetUnitTy()), "receiver")
        let entry = caller.Group().Block()
        // The dynamic class may be a subclass that declares ~init().
        Registered(ir, entry, object, ty, caller.Param(0))
        entry.Exit()
        ir.Finish()

        CheckUnchanged(caller)
        @Expect(Exprs(caller, ExprKind.INTRINSIC).size, 1)
    }

    @TestCase
    func IdentityComparisonsBlockEvenWhenDead(): Unit {
        let ir = OptIR("scalar")
        let bool = ir.types.GetBoolTy()
        let (_, ty) = Class(ir, "Node", [])
        let ref = ir.types.GetRefTy(ty)
        let caller = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "identity")
        let entry = caller.Group().Block()
        let a = entry.Allocate(ref, ty)
        let b = entry.Allocate(ref, ty)
        entry.Binary(ExprKind.EQUAL, bool, a, a)
        entry.Binary(ExprKind.NOTEQUAL, bool, b, b)
        entry.Exit()
        ir.Finish()

        CheckUnchanged(caller)
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 2)
    }

    @TestCase
    func DiamondUsesEntrySlotsEvenWhenOneArmKeepsTheDefault(): Unit {
        for (bothInitialized in [true, false]) {
            let ir = OptIR("scalar")
            let int = ir.types.GetInt64Ty()
            let (_, ty) = Class(ir, "Node", [int])
            let caller = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy(), int, int], int), "join")
            let root = caller.Group()
            let entry = root.Block()
            let left = root.Block()
            let right = root.Block()
            let join = root.Block()
            let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
            let heap = Def(caller, slot)
            let addr = entry.emit.CreateGetElementRef(ir.types.GetRefTy(int), slot, [0], entry.id)
            entry.Branch(caller.Param(0), left, right)
            left.Store(caller.Param(1), addr)
            if (bothInitialized) { right.emit.CreateStoreElementRef(caller.Param(2), slot, [0], right.id) }
            left.Jump(join)
            right.Jump(join)
            let exit = join.Exit(value: Some(join.emit.CreateField(int, slot, [0], join.id)))
            ir.Finish()

            @Assert(ArenaScalarReplacement.RunOnPackage(ir.pkg, jobs: 2), 1)
            caller.Verify()
            @Expect(caller.body.IsDeleted(heap))
            @Expect(Exprs(caller, ExprKind.GET_ELEMENT_REF).size, 0)
            @Expect(Exprs(caller, ExprKind.STORE_ELEMENT_REF).size, 0)
            let allocs = Exprs(caller, ExprKind.ALLOCATE)
            @Assert(allocs.size, 1)
            @Expect(ArenaPayloadType(caller.body, allocs[0]), int)
            @Expect(caller.body.ReadLink(allocs[0]).parent, entry.id)
            let scalar = caller.body.ReadExpr(allocs[0]).result
            let load = caller.body.ReadValue(caller.body.Operand(exit, 0)).defExpr
            @Expect(ArenaKind(caller.body, load), ExprKind.LOAD)
            @Expect(caller.body.Operand(load, 0), scalar)
            let stores = Exprs(caller, ExprKind.STORE)
            @Assert(stores.size, if (bothInitialized) { 3 } else { 2 })
            for (store in stores) { @Expect(caller.body.Operand(store, 1), scalar) }
            let initial = stores.filter({ store => caller.body.ReadLink(store).parent == entry.id })[0]
            let zero = caller.body.ReadValue(caller.body.Operand(initial, 0)).defExpr
            @Expect(ArenaKind(caller.body, zero), ExprKind.CONSTANT)
            @Expect(ir.types.ReadConstant(caller.body.ReadValue(caller.body.Operand(zero, 0)).meta).bits, 0u64)
        }
    }

    @TestCase
    func LoopCarriesClassFieldAndReinitializesBoxAtItsOriginalSite(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, ty) = Class(ir, "Accumulator", [int])
        let caller = ir.Declare(ir.types.GetFuncTy([int, int], int), "loop")
        let root = caller.Group()
        let entry = root.Block()
        let header = root.Block()
        let step = root.Block()
        let done = root.Block()
        let acc = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.emit.CreateStoreElementRef(caller.Param(1), acc, [0], entry.id)
        entry.Jump(header)
        let current = header.emit.CreateField(int, acc, [0], header.id)
        let boxed = header.emit.CreateBox(ir.types.GetBoxTy(int), current, header.id)
        let keepGoing = header.Binary(ExprKind.LT, ir.types.GetBoolTy(), current, caller.Param(0))
        header.Branch(keepGoing, step, done)
        let unboxed = step.emit.CreateUnBoxToValue(int, boxed, step.id)
        let next = step.Binary(ExprKind.ADD, int, unboxed, step.Int(int, 1))
        step.emit.CreateStoreElementRef(next, acc, [0], step.id)
        step.Jump(header)
        let result = done.emit.CreateUnBoxToValue(int, boxed, done.id)
        let exit = done.Exit(value: Some(result))
        ir.Finish()
        caller.Verify()

        @Assert(ArenaScalarReplacement.Run(caller.body), 2)
        caller.Verify()
        @Expect(Exprs(caller, ExprKind.BOX).size, 0)
        @Expect(Exprs(caller, ExprKind.FIELD).size, 0)
        @Expect(Exprs(caller, ExprKind.UNBOX_TO_VALUE).size, 0)
        let allocs = Exprs(caller, ExprKind.ALLOCATE)
        @Assert(allocs.size, 2)
        for (alloc in allocs) {
            @Expect(ArenaPayloadType(caller.body, alloc), int)
            @Expect(caller.body.ReadLink(alloc).parent, entry.id)
        }
        let finalLoad = caller.body.ReadValue(caller.body.Operand(exit, 0)).defExpr
        let boxSlot = caller.body.Operand(finalLoad, 0)
        let initialize = Exprs(caller, ExprKind.STORE).filter({ store => caller.body.Operand(store, 1) == boxSlot })[0]
        @Expect(caller.body.ReadLink(initialize).parent, header.id)
        let seed = caller.body.ReadValue(caller.body.Operand(initialize, 0)).defExpr
        @Expect(ArenaKind(caller.body, seed), ExprKind.LOAD)
        @Expect(caller.body.Operand(seed, 0) != boxSlot)
    }

    @TestCase
    func ManagedReferenceFieldUsesNullInitializedEntrySlot(): Unit {
        let ir = OptIR("scalar")
        let (_, child) = Class(ir, "Child", [])
        let ref = ir.types.GetRefTy(child)
        let (_, ty) = Class(ir, "Parent", [ref])
        let caller = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy(), ref], ref), "gcField")
        let root = caller.Group()
        let entry = root.Block()
        let store = root.Block()
        let read = root.Block()
        let owner = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let allocation = Def(caller, owner)
        entry.Branch(caller.Param(0), store, read)
        store.emit.CreateStoreElementRef(caller.Param(1), owner, [0], store.id)
        store.Jump(read)
        read.Exit(value: Some(read.emit.CreateField(ref, owner, [0], read.id)))
        ir.Finish()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(owner.id), ArenaEscapeState.NoEscape)

        @Assert(ArenaScalarReplacement.RunOnPackage(ir.pkg), 1)
        caller.Verify()
        @Expect(caller.body.IsDeleted(allocation))
        let allocs = Exprs(caller, ExprKind.ALLOCATE)
        @Assert(allocs.size, 1)
        let slot = caller.body.ReadExpr(allocs[0]).result
        @Expect(ArenaPayloadType(caller.body, allocs[0]), ref)
        @Expect(caller.body.ReadLink(allocs[0]).parent, entry.id)
        let stores = Exprs(caller, ExprKind.STORE)
        @Assert(stores.size, 2)
        for (write in stores) { @Expect(caller.body.Operand(write, 1), slot) }
        let initial = stores.filter({ write => caller.body.ReadLink(write).parent == entry.id })[0]
        let zero = caller.body.ReadValue(caller.body.Operand(initial, 0)).defExpr
        @Expect(ArenaKind(caller.body, zero), ExprKind.CONSTANT)
        let literal = caller.body.ReadValue(caller.body.Operand(zero, 0))
        @Expect(literal.typeId, ref)
        @Expect(ir.types.ReadConstant(literal.meta).kind, UInt8(LiteralKindIndex(LiteralKind.NULL)))
    }

    // Rewriting the owner stores the child through a new expression, which the child's own
    // candidate check then looks up by id.
    @TestCase
    func LaterCandidateUsedByInsertedStoreKeepsItsPosition(): Unit {
        let ir = OptIR("scalar")
        let (_, child) = Class(ir, "Child", [])
        let ref = ir.types.GetRefTy(child)
        let (_, ty) = Class(ir, "Parent", [ref])
        let bool = ir.types.GetBoolTy()
        let caller = ir.Declare(ir.types.GetFuncTy([bool], bool), "insertedUse")
        let root = caller.Group()
        let entry = root.Block()
        let read = root.Block()
        let done = root.Block()
        let owner = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let value = entry.Allocate(ref, child)
        let allocations = [Def(caller, owner), Def(caller, value)]
        entry.emit.CreateStoreElementRef(value, owner, [0], entry.id)
        entry.Branch(caller.Param(0), read, done)
        read.emit.CreateField(ref, owner, [0], read.id)
        read.Jump(done)
        done.Exit(value: Some(caller.Param(0)))
        ir.Finish()

        @Assert(ArenaScalarReplacement.RunOnPackage(ir.pkg), 1)
        caller.Verify()
        @Expect(caller.body.IsDeleted(allocations[0]))
        @Expect(caller.body.IsDeleted(allocations[1]), false)
    }

    @TestCase
    func LandingPadFieldAccessBlocksScalarization(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let (_, ty) = Class(ir, "Node", [int])
        let mayThrow = ir.Declare(ir.types.GetFuncTy([], unit), "mayThrow")
        let caller = ir.Declare(ir.types.GetFuncTy([], int), "handler")
        let root = caller.Group()
        let entry = root.Block()
        let ok = root.Block()
        let error = root.Block()
        let owner = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.TryApply(unit, mayThrow, ArenaCallContext(), ok, error)
        ok.Exit(value: Some(ok.Int(int, 0)))
        caller.body.SetCatchTypes(error.id, [])
        error.Exit(value: Some(error.emit.CreateField(int, owner, [0], error.id)))
        ir.Finish()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(owner.id), ArenaEscapeState.NoEscape)
        CheckUnchanged(caller)
    }

    @TestCase
    func UnknownPathAndReadBeforeStoreStay(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, ty) = Class(ir, "Node", [int])
        let ref = ir.types.GetRefTy(ty)
        let caller = ir.Declare(ir.types.GetFuncTy([int], int), "unknownPath")
        let entry = caller.Group().Block()
        let byName = entry.Allocate(ref, ty)
        entry.emit.CreateStoreElementRef(caller.Param(0), byName, [0], entry.id)
        entry.emit.CreateFieldByName(int, byName, ["field0"], entry.id)
        let invalid = entry.Allocate(ref, ty)
        entry.emit.CreateField(int, invalid, [1], entry.id)
        let uninit = entry.Allocate(ref, ty)
        let read = entry.emit.CreateField(int, uninit, [0], entry.id)
        entry.emit.CreateStoreElementRef(caller.Param(0), uninit, [0], entry.id)
        entry.Exit(value: Some(read))
        ir.Finish()

        CheckUnchanged(caller)
    }

    @TestCase
    func OverlappingAggregateAndSubfieldStay(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let pair = ir.types.GetTupleTy([int, int])
        let (_, ty) = Class(ir, "Node", [pair])
        let caller = ir.Declare(ir.types.GetFuncTy([pair], int), "overlap")
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(int, slot, [0, 1], entry.id)))
        ir.Finish()

        CheckUnchanged(caller)
    }

    @TestCase
    func ExclaveCallerRegionAndThrowingAllocationStay(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, ty) = Class(ir, "Node", [int])
        let local = ir.types.WithModal(ty, 2)
        let signature = ir.types.GetFuncTy([int], int)
        let caller = ir.Declare(signature, "region")
        caller.EnableAttr(Attribute.EXCLAVE)
        let entry = caller.Group().Block()
        let regionSlot = entry.Allocate(ir.types.GetRefTy(local), local)
        entry.emit.CreateStoreElementRef(caller.Param(0), regionSlot, [0], entry.id)
        entry.Exit(value: Some(entry.emit.CreateField(int, regionSlot, [0], entry.id)))

        let throwing = ir.Declare(signature, "throwing")
        let root = throwing.Group()
        let start = root.Block()
        let normal = root.Block()
        let error = root.Block()
        let slot = start.emit.CreateTryAllocate(ir.types.GetRefTy(ty), ty, normal.id, error.id, start.id)
        normal.emit.CreateStoreElementRef(throwing.Param(0), slot, [0], normal.id)
        normal.Exit(value: Some(normal.emit.CreateField(int, slot, [0], normal.id)))
        error.Exit(value: Some(throwing.Param(0)))
        let pkg = ir.Finish()
        caller.Verify()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).RegionEscape(regionSlot.id))
        CheckUnchanged(caller)
        throwing.Verify()
        ArenaSetMemRegion().RunOnPackage(pkg)
        caller.Verify()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).RegionEscape(regionSlot.id))
        CheckUnchanged(caller)
        CheckUnchanged(throwing)
        @Expect(Exprs(throwing, ExprKind.TRY_ALLOCATE).size, 1)
    }

    @TestCase
    func SuperclassViewSharesInheritedFieldSlots(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, baseTy) = Class(ir, "Base", [int])
        let ty = Subclass(ir, baseTy, "Derived", [int])
        let caller = ir.Declare(ir.types.GetFuncTy([int, int], int), "upcast")
        let entry = caller.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let view = entry.emit.CreateClassStaticCast(ir.types.GetRefTy(baseTy), slot, entry.id)
        let debug = entry.Debug(ir.types.GetUnitTy(), view, "base")
        let inherited = entry.emit.CreateStoreElementRef(caller.Param(0), view, [0], entry.id)
        let own = entry.emit.CreateStoreElementRef(caller.Param(1), slot, [1], entry.id)
        let viaExact = entry.emit.CreateField(int, slot, [0], entry.id)
        let ptr = entry.emit.CreateGetElementRef(ir.types.GetRefTy(int), view, [0], entry.id)
        let viaView = entry.Load(int, ptr)
        // Casting the view back to the exact class still names the same object.
        let back = entry.emit.CreateClassStaticCast(ir.types.GetRefTy(ty), view, entry.id)
        let mine = entry.emit.CreateField(int, back, [1], entry.id)
        let sum = entry.Binary(ExprKind.ADD, int, viaExact, viaView)
        let total = entry.Binary(ExprKind.ADD, int, sum, mine)
        entry.Exit(value: Some(total))
        let pkg = ir.Finish()
        caller.Verify()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(slot.id), ArenaEscapeState.NoEscape)
        let erased = [slot, view, debug, inherited, own, viaExact, ptr, viaView, back, mine].map({ v => Def(caller, v) })

        let changed = ArenaScalarReplacement.RunOnPackage(pkg, jobs: 2)
        caller.Verify()
        @Assert(changed, 1)
        for (expr in erased) { @Expect(caller.body.IsDeleted(expr)) }
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 0)
        @Expect(Exprs(caller, ExprKind.CLASS_STATIC_CAST).size, 0)
        @Expect(caller.body.Operand(Def(caller, sum), 0), caller.Param(0).id)
        @Expect(caller.body.Operand(Def(caller, sum), 1), caller.Param(0).id)
        @Expect(caller.body.Operand(Def(caller, total), 1), caller.Param(1).id)
    }

    @TestCase
    func SuperclassViewAcrossDiamondUsesEntrySlot(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, baseTy) = Class(ir, "Base", [int])
        let ty = Subclass(ir, baseTy, "Derived", [])
        let caller = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy(), int, int], int), "join")
        let root = caller.Group()
        let entry = root.Block()
        let left = root.Block()
        let right = root.Block()
        let join = root.Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let view = entry.emit.CreateClassStaticCast(ir.types.GetRefTy(baseTy), slot, entry.id)
        entry.emit.CreateStoreElementRef(caller.Param(1), view, [0], entry.id)
        entry.Branch(caller.Param(0), left, right)
        left.emit.CreateStoreElementRef(caller.Param(2), view, [0], left.id)
        left.Jump(join)
        right.Jump(join)
        let read = join.emit.CreateField(int, view, [0], join.id)
        join.Exit(value: Some(read))
        ir.Finish()
        caller.Verify()
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(slot.id), ArenaEscapeState.NoEscape)
        let heap = Def(caller, slot)
        let cast = Def(caller, view)

        let changed = ArenaScalarReplacement.Run(caller.body)
        caller.Verify()
        @Assert(changed, 1)
        @Expect(caller.body.IsDeleted(heap))
        @Expect(caller.body.IsDeleted(cast))
        @Expect(Exprs(caller, ExprKind.CLASS_STATIC_CAST).size, 0)
        @Expect(Exprs(caller, ExprKind.FIELD).size, 0)
        @Expect(Exprs(caller, ExprKind.STORE_ELEMENT_REF).size, 0)
        let allocs = Exprs(caller, ExprKind.ALLOCATE)
        @Assert(allocs.size, 1)
        @Expect(ArenaPayloadType(caller.body, allocs[0]), int)
        @Expect(caller.body.ReadLink(allocs[0]).parent, entry.id)
    }

    @TestCase
    func ComparedDowncastAndPublishedViewsStay(): Unit {
        let ir = OptIR("scalar")
        let int = ir.types.GetInt64Ty()
        let (_, baseTy) = Class(ir, "Base", [int])
        let ty = Subclass(ir, baseTy, "Derived", [int])
        let baseRef = ir.types.GetRefTy(baseTy)
        let ref = ir.types.GetRefTy(ty)
        let caller = ir.Declare(ir.types.GetFuncTy([int], ir.types.GetUnitTy()), "views")
        let entry = caller.Group().Block()
        let compared = entry.Allocate(ref, ty)
        let narrowed = entry.Allocate(baseRef, baseTy)
        let stored = entry.Allocate(ref, ty)
        let memory = entry.Allocate(ir.types.GetRefTy(baseRef), baseRef)
        let identity = entry.emit.CreateClassStaticCast(baseRef, compared, entry.id)
        entry.Binary(ExprKind.EQUAL, ir.types.GetBoolTy(), identity, identity)
        let downcast = entry.emit.CreateClassStaticCast(ref, narrowed, entry.id)
        entry.emit.CreateField(int, downcast, [0], entry.id)
        let published = entry.emit.CreateClassStaticCast(baseRef, stored, entry.id)
        entry.Store(published, memory)
        for (slot in [compared, narrowed, stored]) {
            entry.emit.CreateStoreElementRef(caller.Param(0), slot, [0], entry.id)
            entry.emit.CreateField(int, slot, [0], entry.id)
        }
        entry.Exit()
        ir.Finish()
        let facts = ArenaEscapeAnalysis.AnalyzeFunction(caller.body)
        for (slot in [compared, narrowed, stored]) {
            @Expect(facts.EscapeState(slot.id), ArenaEscapeState.NoEscape)
        }

        CheckUnchanged(caller)
        @Expect(Exprs(caller, ExprKind.CLASS_STATIC_CAST).size, 3)
        @Expect(Exprs(caller, ExprKind.ALLOCATE).size, 4)
    }
}
