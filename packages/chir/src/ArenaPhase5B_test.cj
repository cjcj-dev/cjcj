package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.GlobalOptions
import cjcj::incremental_compilation.{CompilationCache, IncreKind}
import cjcj::utils.HAS_INITED_IDENT

private class Phase5BFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package

    init() {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("phase5b")
    }

    func Define(name: String, parameters!: Array<Type> = [], result!: Option<Type> = None,
        cfunc!: Bool = false): (Function, Block) {
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(parameters), result ?? c.GetUnitTy(), isCFunc: cfunc), name,
            srcCodeIdentifier: name, packageName: pkg.GetName())
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        for (ty in parameters) { b.CreateParameter(ty, DebugLocation(), fn) }
        return (fn, entry)
    }

    func Exit(block: Block): Unit { block.AppendExpression(b.CreateExit(None, block)) }

    func Number(block: Block, number: Int64): LocalVar {
        let expr = b.CreateConstant(c.GetInt64Ty(), IntLiteral(number), block)
        block.AppendExpression(expr)
        return expr.GetResult().getOrThrow()
    }

    func Import(): ChirArenaPackage { ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1) }
}

private func Phase5BBody(pkg: ChirArenaPackage, fn: Function): ChirFuncArena {
    return pkg.GetBody(pkg.typeArena.PreparedFunction(fn)).getOrThrow()
}

private func Phase5BEntry(body: ChirBodyReader): BlockId {
    return body.ReadGroup(body.RootGroup()).entry
}

private func Phase5BKinds(body: ChirBodyReader, block: BlockId): Array<Int64> {
    let result = ArrayList<Int64>()
    var expr = body.ReadBlock(block).firstExpr
    while (expr != ARENA_INVALID_ID) {
        result.add(Int64(body.ReadExpr(expr).kind))
        expr = body.ReadLink(expr).next
    }
    return result.toArray()
}

private func Phase5BLegacyKinds(block: Block): Array<Int64> {
    return block.GetExpressions().toArray().map({ expr => ExprKindIndex(expr.GetExprKind()) })
}

private func Phase5BGraph(body: ChirBodyReader): Array<String> {
    let order = ArrayList<BlockId>([Phase5BEntry(body)])
    let positions = HashMap<BlockId, Int64>([(order[0], 0)])
    let shape = ArrayList<String>()
    var i = 0i64
    while (i < order.size) {
        let block = order[i]
        var state = ""
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            state += ExprKindName(ArenaExprKind(body.ReadExpr(expr).kind)) + " "
            for (k in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                let target = body.ReadValue(body.Operand(expr, k)).meta
                if (!positions.contains(target)) {
                    positions[target] = order.size
                    order.add(target)
                }
                state += positions[target].toString() + " "
            }
            expr = body.ReadLink(expr).next
        }
        shape.add(state)
        i++
    }
    return shape.toArray()
}

@Test
public class ArenaPhase5BTest {
    @TestCase
    public func memberPathsMatchLegacyAcrossWorkerCounts(): Unit {
        let f = Phase5BFixture()
        let base = f.b.CreateClassDef(f.pkg.GetName(), "Base")
        f.pkg.AddClass(base)
        let baseType = f.c.GetClassTy(base, ArrayList<Type>())
        base.SetType(baseType)
        base.AddInstanceVar(MemberVarInfo("field", f.c.GetInt64Ty()))
        let child = f.b.CreateClassDef(f.pkg.GetName(), "Child")
        f.pkg.AddClass(child)
        let childType = f.c.GetClassTy(child, ArrayList<Type>())
        child.SetType(childType)
        child.SetSuperClassTy(baseType)
        child.AddInstanceVar(MemberVarInfo("field", f.c.GetInt64Ty()))
        let t = f.c.GetGenericTy("T")
        let holder = f.b.CreateStructDef(f.pkg.GetName(), "Holder")
        f.pkg.AddStruct(holder)
        holder.EnableAttr(Attribute.GENERIC)
        holder.AddGenericTypeParam(t)
        holder.SetType(f.c.GetStructTy(holder, ArrayList<Type>([t])))
        holder.AddInstanceVar(MemberVarInfo("member", t))
        let concrete = f.c.GetStructTy(holder, ArrayList<Type>([childType]))
        let ref = f.c.GetRefTy(concrete)
        let names = ArrayList<String>(["member", "field"])
        let funcs = ArrayList<Function>()
        for (i in 0..16) {
            let (fn, block) = f.Define("memberPath${i}", parameters: [concrete, ref])
            let (value, address) = (fn.GetParam(0), fn.GetParam(1))
            let field = f.b.CreateFieldByName(f.c.GetInt64Ty(), value, names, block)
            block.AppendExpression(field)
            let place = f.b.CreateGetElementByName(f.c.GetRefTy(f.c.GetInt64Ty()), address, names, block)
            block.AppendExpression(place)
            block.AppendExpression(f.b.CreateStoreElementByName(field.GetResult().getOrThrow(), address, names, block))
            f.Exit(block)
            funcs.add(fn)
        }
        let one = f.Import()
        let eight = f.Import()
        UpdateMemberVarPath(f.b).RunOnPackage(f.pkg)
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let entry = fn.GetEntryBlock().getOrThrow()
            let a = Phase5BBody(one, fn).Freeze(verify: true)
            let b = Phase5BBody(eight, fn).Freeze(verify: true)
            @Assert(Phase5BKinds(a, Phase5BEntry(a)), Phase5BLegacyKinds(entry))
            @Assert(Phase5BKinds(b, Phase5BEntry(b)), Phase5BLegacyKinds(entry))
            var left = a.ReadBlock(Phase5BEntry(a)).firstExpr
            var right = b.ReadBlock(Phase5BEntry(b)).firstExpr
            let legacyExpressions = entry.GetExpressions()
            for (i in 0..3) {
                let expected = match (legacyExpressions[i]) {
                    case field: Field => field.GetPath()
                    case get: GetElementRef => get.GetPath()
                    case store: StoreElementRef => store.GetPath()
                    case _ => throw IllegalStateException("expected a rewritten member")
                }
                @Expect(ArenaExprWords(a, left), expected.toArray())
                @Expect(ArenaExprWords(a, left), ArenaExprWords(b, right))
                @Expect(left, right)
                @Expect(a.ReadExpr(left).result, b.ReadExpr(right).result)
                left = a.ReadLink(left).next
                right = b.ReadLink(right).next
            }
        }
    }

    @TestCase
    public func flattenRangesAndIteratorsMatchLegacyControlFlow(): Unit {
        let f = Phase5BFixture()
        let funcs = ArrayList<Function>()
        for (kind in [ExprKind.FORIN_RANGE, ExprKind.FORIN_ITER, ExprKind.FORIN_CLOSED_RANGE]) {
            let (fn, block) = f.Define(ExprKindName(kind), parameters: [
                f.c.GetRefTy(f.c.GetInt64Ty()), f.c.GetRefTy(f.c.GetBoolTy())
            ])
            let induction = fn.GetParam(0)
            let cond = fn.GetParam(1)
            let loop: ForIn = match (kind) {
                case ExprKind.FORIN_RANGE => f.b.CreateForInRange(f.c.GetUnitTy(), induction, cond, block)
                case ExprKind.FORIN_ITER => f.b.CreateForInIter(f.c.GetUnitTy(), induction, cond, block)
                case _ => f.b.CreateForInClosedRange(f.c.GetUnitTy(), induction, cond, block)
            }
            let groups = Array<BlockGroup>(3, { _ => f.b.CreateBlockGroup(fn) })
            loop.InitBlockGroups(groups[0], groups[1], groups[2])
            block.AppendExpression(loop)
            for (i in 0..groups.size) {
                let entry = f.b.CreateBlock(groups[i])
                groups[i].SetEntryBlock(entry)
                f.Number(entry, i)
                f.Exit(entry)
            }
            f.Number(block, 42)
            f.Exit(block)
            funcs.add(fn)
        }
        let arena = f.Import()
        FlatForInExpr(f.b).RunOnPackage(f.pkg)
        ArenaFlatForIn().RunOnPackage(arena, jobs: 3)
        let legacy = f.Import()
        for (fn in funcs) {
            let actual = Phase5BBody(arena, fn).Freeze(verify: true)
            let expected = Phase5BBody(legacy, fn).Freeze(verify: true)
            @Expect(Phase5BGraph(actual), Phase5BGraph(expected))
        }
    }

    @TestCase
    public func hasInitedGuardsConstructorsAndFinalizers(): Unit {
        let f = Phase5BFixture()
        let def = f.b.CreateClassDef(f.pkg.GetName(), "Resource")
        f.pkg.AddClass(def)
        let ty = f.c.GetClassTy(def, ArrayList<Type>())
        def.SetType(ty)
        let receiver = f.c.GetRefTy(ty)
        let (ctor, entry) = f.Define("construct", parameters: [receiver], result: receiver)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        def.AddMethod(ctor)
        let slot = f.b.CreateAllocate(f.c.GetRefTy(receiver), receiver, entry)
        entry.AppendExpression(slot)
        ctor.SetReturnValue(slot.GetResult().getOrThrow())
        entry.AppendExpression(f.b.CreateStore(ctor.GetParam(0), slot.GetResult().getOrThrow(), entry))
        f.Exit(entry)
        let (finalizer, cleanup) = f.Define("finalize", parameters: [receiver])
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        def.AddMethod(finalizer)
        f.Exit(cleanup)
        let arena = f.Import()
        MarkClassHasInited(f.b).RunOnPackage(f.pkg)
        ArenaMarkClassHasInited().RunOnPackage(arena, jobs: 2)
        let row = arena.typeArena.ReadDefinition(arena.typeArena.ImportDefinition(def))
        @Assert(row.members.len, 1u32)
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(row.members, 0))
        @Expect(arena.typeArena.ReadString(member.name), HAS_INITED_IDENT)
        let expected = f.Import()
        for (fn in [ctor, finalizer]) {
            @Expect(Phase5BGraph(Phase5BBody(arena, fn).Freeze(verify: true)),
                Phase5BGraph(Phase5BBody(expected, fn).Freeze(verify: true)))
        }
    }

    @TestCase
    public func noSideEffectWhitelistMatchesLegacyDeclarations(): Unit {
        let f = Phase5BFixture()
        let float = f.c.GetFloat64Ty()
        let signature = f.c.GetFuncTy(ArrayList<Type>([float]), float)
        let pure = f.b.CreateFunction(signature, "round", srcCodeIdentifier: "round", packageName: "std.math")
        pure.EnableAttr(Attribute.IMPORTED)
        let impure = f.b.CreateFunction(signature, "roundOther", srcCodeIdentifier: "round", packageName: "phase5b")
        impure.EnableAttr(Attribute.IMPORTED)
        let arena = f.Import()
        @Expect(NoSideEffectMarker().RunOnPackage(f.pkg), 1)
        pure.DisableAttr(Attribute.NO_SIDE_EFFECT)
        @Expect(ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: 2), 1)
        let types = arena.typeArena
        @Expect((types.ReadFunction(types.PreparedFunction(pure)).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, true)
        @Expect((types.ReadFunction(types.PreparedFunction(impure)).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, false)
    }

    @TestCase
    public func recursiveStructFieldBoxesAndUnboxesLikeLegacy(): Unit {
        let f = Phase5BFixture()
        let def = f.b.CreateStructDef(f.pkg.GetName(), "Recursive")
        f.pkg.AddStruct(def)
        let ty = f.c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("child", ty))
        let (fn, entry) = f.Define("boxRecursive", parameters: [ty, f.c.GetRefTy(ty)])
        let path = ArrayList<UInt64>([0])
        entry.AppendExpression(f.b.CreateStoreElementRef(fn.GetParam(0), fn.GetParam(1), path, entry))
        let field = f.b.CreateField(ty, fn.GetParam(0), path, entry)
        entry.AppendExpression(field)
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), field.GetResult().getOrThrow(), "projected", entry))
        f.Exit(entry)
        let arena = f.Import()
        BoxRecursionValueType(f.pkg, f.b).Run()
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(entry))
        let defInfo = arena.typeArena.ReadDefinition(arena.typeArena.ImportDefinition(def))
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(defInfo.members, 0))
        @Expect(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena, member.typeId), TypeKind.TYPE_BOXTYPE), true)
    }

    @TestCase
    public func regionBoundariesMatchLegacyOnModalCalls(): Unit {
        let f = Phase5BFixture()
        let cls = f.b.CreateClassDef(f.pkg.GetName(), "RegionClass")
        f.pkg.AddClass(cls)
        let ty = f.c.GetClassTy(cls, ArrayList<Type>())
        cls.SetType(ty)
        let local = f.c.GetRefTy(f.c.GetClassTy(cls, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST)))
        let target = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([local]), f.c.GetUnitTy()), "localTarget")
        target.EnableAttr(Attribute.IMPORTED)
        f.b.CreateParameter(local, DebugLocation(), target)
        let (fn, block) = f.Define("regionCaller", parameters: [local])
        block.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), target,
            FuncCallContext(args: ArrayList<Value>([fn.GetParam(0)])), block))
        f.Exit(block)
        let arena = f.Import()
        SetMemRegion(f.b).RunOnPackage(f.pkg)
        ArenaSetMemRegion().RunOnPackage(arena)
        let a = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(a, Phase5BEntry(a)), Phase5BLegacyKinds(block))
        @Expect(ArenaExprKind(a.ReadExpr(a.ReadBlock(Phase5BEntry(a)).firstExpr).kind), ExprKind.START_REGION)
    }

    @TestCase
    public func vtableUpdateResolvesVirtualOffset(): Unit {
        let f = Phase5BFixture()
        let cls = f.b.CreateClassDef(f.pkg.GetName(), "Dispatch")
        f.pkg.AddClass(cls)
        let ty = f.c.GetClassTy(cls, ArrayList<Type>())
        cls.SetType(ty)
        let ref = f.c.GetRefTy(ty)
        let (method, entry) = f.Define("target", parameters: [ref])
        f.Exit(entry)
        method.EnableAttr(Attribute.VIRTUAL)
        method.EnableAttr(Attribute.PUBLIC)
        cls.AddMethod(method)
        let sig = method.GetFuncType().getOrThrow()
        let methodInfo = VirtualMethodInfo(FuncSigInfo(sig, funcName: "target"), Some(method), AttributeInfo(),
            sig, ty, f.c.GetUnitTy())
        let table = VTableInDef()
        table.AddNewItemToTypeVTable(ty, methodInfo)
        cls.SetVTable(table)
        let (host, block) = f.Define("callVirtual", parameters: [ref])
        let invoke = f.b.CreateInvoke(f.c.GetUnitTy(),
            InvokeCallContext(method, host.GetParam(0), FuncCallContext(thisType: Some(ref))), block)
        block.AppendExpression(invoke)
        f.Exit(block)
        let arena = f.Import()
        let legacy = GenerateVTable(f.pkg, ArrayList<CustomTypeDef>([cls]), f.b, GlobalOptions(), "phase5b")
        legacy.UpdateFuncCall()
        ArenaVTable(arena, f.b).UpdateFuncCall()
        let body = Phase5BBody(arena, host).Freeze(verify: true)
        let expr = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let payload = ArenaExprWords(body, expr)
        @Expect(payload[3], 1u64)
        @Expect(payload[4], invoke.GetStoredVirMethodOffset().getOrThrow())
    }

    private func VirtualWrapperFixture(): (Phase5BFixture, StructDef, ClassDef) {
        let f = Phase5BFixture()
        let any = f.b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, ArrayList<Type>())
        any.SetType(anyType)
        f.c.SetAnyTy(anyType)
        let base = f.b.CreateClassDef(f.pkg.GetName(), "Readable", "Readable", isClass: false)
        f.pkg.AddClass(base)
        let baseTy = f.c.GetClassTy(base, ArrayList<Type>())
        base.SetType(baseTy)
        let shape = f.b.CreateStructDef(f.pkg.GetName(), "_CN6ReaderE")
        f.pkg.AddStruct(shape)
        let shapeTy = f.c.GetStructTy(shape, ArrayList<Type>())
        shape.SetType(shapeTy)
        shape.AddImplementedInterfaceTy(baseTy)
        let abstractSig = f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(baseTy)]), f.c.GetUnitTy())
        let method = f.b.CreateFunction(abstractSig, "baseRead", srcCodeIdentifier: "read", packageName: f.pkg.GetName())
        method.EnableAttr(Attribute.ABSTRACT)
        method.EnableAttr(Attribute.PUBLIC)
        base.AddMethod(method)
        let (raw, block) = f.Define("_CN4readHv", parameters: [shapeTy])
        raw.SetSrcCodeIdentifier("read")
        shape.AddMethod(raw)
        raw.EnableAttr(Attribute.PUBLIC)
        f.Exit(block)
        let baseInfo = VirtualMethodInfo(FuncSigInfo(abstractSig, funcName: "read"), Some(method), method.GetAttributeInfo(),
            abstractSig, baseTy, f.c.GetUnitTy())
        let rawSig = raw.GetFuncType().getOrThrow()
        let shapeInfo = VirtualMethodInfo(FuncSigInfo(rawSig, funcName: "read"), Some(raw), raw.GetAttributeInfo(),
            rawSig, shapeTy, f.c.GetUnitTy())
        let baseTable = VTableInDef()
        baseTable.AddNewItemToTypeVTable(baseTy, baseInfo)
        base.SetVTable(baseTable)
        let shapeTable = VTableInDef()
        shapeTable.AddNewItemToTypeVTable(baseTy, shapeInfo)
        shape.SetVTable(shapeTable)
        return (f, shape, base)
    }

    @TestCase
    public func vtableCreatesArenaWrapperForAbstractInterfaceSlot(): Unit {
        let (legacy, legacyStruct, _) = VirtualWrapperFixture()
        WrapVirtualFunc(legacy.b, CompilationCache(), IncreKind.INVALID, false).CheckAndWrap(legacyStruct)
        let legacyTable = legacyStruct.GetDefVTable().GetTypeVTables()[0]
        let expected = legacyTable.GetVirtualMethods()[0].GetVirtualMethod().getOrThrow()
        let (f, structDef, interfaceDef) = VirtualWrapperFixture()
        let arena = f.Import()
        ArenaVTable(arena, f.b).CreateWrapperBodies(ArrayList<CustomTypeDef>([interfaceDef, structDef]))
        let types = arena.typeArena
        let row = types.ReadDefinition(types.ImportDefinition(structDef))
        let table = types.ReadVTable(types.DeclarationIdAt(row.vtables, 0))
        let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(types.ReadString(types.ReadFunction(method.implementation).name), expected.GetIdentifier())
        @Expect(row.methods.len, 2u32)
        let body = arena.GetBody(method.implementation).getOrThrow().Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(expected.GetEntryBlock().getOrThrow()))
    }

    @TestCase
    public func constEvalRewritesScalarGlobalAndDetachesInitializer(): Unit {
        let f = Phase5BFixture()
        let (fn, block) = f.Define("answerInit")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), "answer")
        global.EnableAttr(Attribute.CONST)
        global.SetInitFunc(fn)
        block.AppendExpression(f.b.CreateStore(f.Number(block, 67), global, block))
        f.Exit(block)
        let (packageInit, entry) = f.Define("packageInit")
        f.pkg.SetPackageInitFunc(packageInit)
        f.pkg.SetPackageLiteralInitFunc(packageInit)
        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), entry))
        f.Exit(entry)
        let arena = f.Import()
        let id = arena.typeArena.PreparedFunction(fn)
        let globalId = arena.typeArena.PreparedGlobal(global)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ConstEvalPass(f.b, diag).RunOnPackage(f.pkg, ArrayList<Function>([fn]), ArrayList<BCHIR>())
        ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
        let row = arena.typeArena.ReadGlobal(globalId)
        @Expect(row.initializerKind, 1u8)
        let value = global.GetInitializer().getOrThrow()
        @Expect(arena.typeArena.ReadConstant(row.initializer).bits, (value as IntLiteral).getOrThrow().GetUnsignedVal())
        @Expect(arena.HasBody(id), false)
        let body = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(entry))
    }

    @TestCase
    public func importedBodiesDetachAndGlobalUsesMatchLegacy(): Unit {
        let f = Phase5BFixture()
        let (fn, body) = f.Define("importedBody")
        fn.EnableAttr(Attribute.IMPORTED)
        let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), "importedStorage")
        body.AppendExpression(f.b.CreateStore(f.Number(body, 17), global, body))
        f.Exit(body)
        let (user, entry) = f.Define("useImported")
        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), entry))
        f.Exit(entry)
        let arena = f.Import()
        let old = Phase5BBody(arena, fn)
        let count = old.ExprCount()
        ReplaceSrcCodeImportedVal(f.pkg).Run(ArrayList<Function>([fn]), ArrayList<GlobalVar>(),
            ArrayList<ClassDef>(), ArrayList<Function>())
        ArenaReplaceSrcCodeImportedVal().Run(arena)
        let id = arena.typeArena.PreparedFunction(fn)
        @Expect(arena.HasBody(id), fn.GetBody().isSome())
        @Expect(arena.typeArena.ReadFunction(id).defined, false)
        @Expect(old.Freeze(verify: true).ExprCount(), count)
        arena.RebuildGlobalUses()
        @Expect(arena.funcUses[id].size, fn.GetUsers().size)
        @Expect(arena.globalUses.contains(arena.typeArena.PreparedGlobal(global)), false)
        let verified = Phase5BBody(arena, user).Freeze(verify: true)
        @Expect(Phase5BKinds(verified, Phase5BEntry(verified)), Phase5BLegacyKinds(entry))
    }

    @TestCase
    public func eraseDebugMatchesLegacyAndKeepsRuntimeParameter(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("debugValues", parameters: [f.c.GetInt64Ty()])
        let constant = f.Number(entry, 23)
        let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), "globalDebug")
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), constant, "constant", entry))
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), global, "global", entry))
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), fn.GetParam(0), "parameter", entry))
        f.Exit(entry)
        let arena = f.Import()
        ArenaEraseDebugExpr().RunOnPackage(arena)
        for (expr in entry.GetExpressions()) {
            if (expr.GetExprKind() == ExprKind.DEBUGEXPR &&
                (expr.GetOperand(0).IsGlobal() || expr.GetOperand(0).IsCompileTimeValue())) { expr.RemoveSelfFromBlock() }
        }
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(entry))
        let param = body.IdAt(ArenaSpan(start: body.ReadGroup(body.RootGroup()).paramStart, len: 1), 0)
        @Expect(body.GetDebugExpr(param) != ARENA_INVALID_ID, true)
    }

    @TestCase
    public func cffiWrapsAddressUsesAndRetainsDirectCallee(): Unit {
        let f = Phase5BFixture()
        let (raw, ret) = f.Define("cExport", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        f.Exit(ret)
        let (user, entry) = f.Define("cffiUser")
        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), raw, FuncCallContext(), entry))
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), raw, "address", entry))
        f.Exit(entry)
        let arena = f.Import()
        ArenaCFFIFuncWrapper().RunOnPackage(arena, declarations: Some(f.pkg))
        let body = Phase5BBody(arena, user).Freeze(verify: true)
        let rawId = arena.typeArena.PreparedFunction(raw)
        let apply = body.ReadBlock(Phase5BEntry(body)).firstExpr
        @Expect(body.ReadValue(body.Operand(apply, 0)).meta, rawId)
        let debug = body.ReadLink(apply).next
        let wrapper = body.ReadValue(body.Operand(debug, 0)).meta
        @Expect(wrapper != rawId, true)
        @Expect(arena.typeArena.ReadFunction(wrapper).isCFFIWrapper, true)
        @Expect(arena.typeArena.ReadFunction(rawId).attrBits & ArenaAttr(Attribute.NO_INLINE), ArenaAttr(Attribute.NO_INLINE))
        let wrapped = arena.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        @Expect(Phase5BKinds(wrapped, Phase5BEntry(wrapped)),
            [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.ALLOCATE),
                ExprKindIndex(ExprKind.STORE), ExprKindIndex(ExprKind.EXIT)])
        @Expect(arena.funcUses[rawId].size, 2)
    }

    @TestCase
    public func annotationsAcceptUnrestrictedCustomTargets(): Unit {
        let f = Phase5BFixture()
        let annotation = f.b.CreateClassDef(f.pkg.GetName(), "Allowed", "Allowed")
        f.pkg.AddClass(annotation)
        annotation.SetType(f.c.GetClassTy(annotation, ArrayList<Type>()))
        annotation.SetAnnotationTargets(ArrayList<GlobalVar>())
        let (fn, entry) = f.Define("annotated")
        fn.GetAnnoInfo().Add("Allowed")
        f.Exit(entry)
        let pkg = f.Import()
        let expected = AnnotationChecker(f.pkg, BasicDiagnosticEngine()).Run()
        @Expect(ArenaAnnotationChecker(pkg, BasicDiagnosticEngine()).Run(declarations: Some(f.pkg)), expected)
        Phase5BBody(pkg, fn).Freeze(verify: true)
    }

    @TestCase
    public func sanitizerStackDepthMatchesLegacyEntryInstrumentation(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("stackProbe")
        f.Exit(entry)
        f.pkg.SetPackageInitFunc(fn)
        let pkg = f.Import()
        let options = GlobalOptions()
        options.sancovOption.stackDepth = true
        @Expect(SanitizerCoverage(options, f.b).RunOnPackage(f.pkg, BasicDiagnosticEngine(), false), true)
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()), true)
        let body = Phase5BBody(pkg, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(entry))
        let call = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let callee = body.ReadValue(body.Operand(call, 0)).meta
        @Expect(ArenaSymbolName(pkg.typeArena, pkg.typeArena.ReadFunction(callee).name), "__cj_sancov_update_stack_depth")
    }

    @TestCase
    public func sanitizerCountersAndInitializersMatchLegacy(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("instrumented")
        f.Exit(entry)
        let (packageInit, block) = f.Define("packageInit")
        packageInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let flag = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(true), block)
        block.AppendExpression(yes)
        block.AppendExpression(f.b.CreateStore(yes.GetResult().getOrThrow(), flag, block))
        f.Exit(block)
        f.pkg.SetPackageInitFunc(packageInit)
        let arena = f.Import()
        let options = GlobalOptions()
        options.sancovOption.inline8bitCounters = true
        options.sancovOption.inlineBoolFlag = true
        options.sancovOption.tracePCGuard = true
        @Expect(SanitizerCoverage(options, f.b).RunOnPackage(f.pkg, BasicDiagnosticEngine(), false), true)
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(arena, BasicDiagnosticEngine()), true)
        let actual = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(actual, Phase5BEntry(actual)), Phase5BLegacyKinds(entry))
        let initialize = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(Phase5BKinds(initialize, Phase5BEntry(initialize)), Phase5BLegacyKinds(block))
        for (id in arena.globals) {
            let row = arena.typeArena.ReadGlobal(id)
            if (id == arena.typeArena.PreparedGlobal(flag)) { continue }
            let legacy = f.pkg.TryGetGlobalVar(arena.typeArena.ReadString(row.name)).getOrThrow()
            let expected = legacy.GetInitFunc().getOrThrow().GetEntryBlock().getOrThrow()
            let body = arena.GetBody(row.initializer).getOrThrow().Freeze(verify: true)
            @Expect(Phase5BKinds(body, Phase5BEntry(body)), Phase5BLegacyKinds(expected))
        }
    }

    @TestCase
    public func runtimeCheckersFollowDirectCallsAndDeduplicateReports(): Unit {
        let f = Phase5BFixture()
        let (root, block) = f.Define("constrained")
        let (callee, entry) = f.Define("callee")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        block.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), callee, FuncCallContext(), block))
        let cycle = f.b.CreateApply(f.c.GetUnitTy(), root, FuncCallContext(), entry)
        entry.AppendExpression(cycle)
        let sources = BasicSourceManager()
        let path = "arena_runtime_checks.cj"
        let file = UInt32(sources.AddSource(path, "constrained()"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 14))
        cycle.SetDebugLocation(loc)
        root.SetDebugLocation(loc)
        root.SetPropLocation(loc)
        callee.SetDebugLocation(loc)
        callee.SetPropLocation(loc)
        let (unrelated, other) = f.Define("unrelated")
        f.Exit(other)
        f.Exit(block)
        f.Exit(entry)
        let arena = f.Import()
        let body = Phase5BBody(arena, callee).Freeze(verify: true)
        let id = arena.typeArena.PreparedFunction(callee)
        let outside = arena.typeArena.PreparedFunction(unrelated)
        let expr = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let legacyDiag = BasicDiagnosticEngine()
        legacyDiag.SetSourceManager(sources)
        let arenaDiag = BasicDiagnosticEngine()
        arenaDiag.SetSourceManager(sources)
        let legacyHeap = NoHeapAllocChecker(legacyDiag)
        let arenaHeap = ArenaNoHeapAllocChecker(arenaDiag)
        legacyHeap.RunOnPackage(f.pkg)
        arenaHeap.RunOnPackage(arena)
        let legacyBarrierDiag = BasicDiagnosticEngine()
        legacyBarrierDiag.SetSourceManager(sources)
        let arenaBarrierDiag = BasicDiagnosticEngine()
        arenaBarrierDiag.SetSourceManager(sources)
        let legacyBarrier = NoWriteBarrierRecChecker(legacyBarrierDiag)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(arenaBarrierDiag)
        legacyBarrier.RunOnPackage(f.pkg)
        arenaBarrier.RunOnPackage(arena)
        for (_ in 0..2) {
            legacyHeap.CheckFunction(callee, Some(entry.GetExpressions()[0]), "allocation")
            arenaHeap.CheckFunction(id, Some(expr), "allocation")
            legacyBarrier.CheckFunction(callee, Some(entry.GetExpressions()[0]))
            arenaBarrier.CheckFunction(id, Some(expr))
        }
        arenaHeap.CheckFunction(outside, None, "allocation")
        arenaBarrier.CheckFunction(outside, None)
        @Expect(legacyDiag.GetErrorCount(), 1)
        @Expect(arenaDiag.GetErrorCount(), legacyDiag.GetErrorCount())
        @Expect(legacyBarrierDiag.GetErrorCount(), 1)
        @Expect(arenaBarrierDiag.GetErrorCount(), legacyBarrierDiag.GetErrorCount())
    }
}
