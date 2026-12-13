package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRDefinition, BCHIRPushOpWithName, BCHIRSClassInfo}
import cjcj::chir.ser.{ArenaTestWireBytes, CHIRSerializer, ChirArenaDeserializer, ChirArenaSerializer}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagCategory
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::basic.Linkage as BasicLinkage
import cjcj::flatbuffers.DetachedBuffer
import cjcj::option.GlobalOptions
import cjcj::utils.{CFFI_FUNC_SUFFIX, HAS_INITED_IDENT, OverflowStrategy}

private class Phase5BFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package

    init(packageName!: String = "phase5b") {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage(packageName)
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

private func Phase5BRoundTrip(wire: ChirArenaWirePackage): ChirArenaWirePackage {
    return Phase5BDecode(ChirArenaSerializer.Serialize(wire))
}

private func Phase5BDecode(data: DetachedBuffer): ChirArenaWirePackage {
    try {
        return ChirArenaDeserializer.Deserialize(Array<UInt8>(data.size, { i =>
            unsafe { data.GetBufferPointer().read(i) }
        }))
    } finally {
        data.close()
    }
}

private func Phase5BFunctionNamed(wire: ChirArenaWirePackage, name: String): ChirFuncArena {
    for (body in wire.functions) {
        if (ArenaSymbolName(wire.types, wire.types.ReadFunction(body.FunctionId()).name) == name) { return body }
    }
    throw IllegalArgumentException("missing CHIR function " + name)
}

private func Phase5BSuccessor(body: ChirBodyReader, block: BlockId, index: UInt32): BlockId {
    let term = body.ReadBlock(block).lastExpr
    return body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + index)).meta
}

@Test
public class ArenaPhase5BTest {
    private func MemberPathFixture(): (Phase5BFixture, ArrayList<Function>) {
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
        return (f, funcs)
    }

    @TestCase
    public func memberPathsResolveAcrossWorkerCounts(): Unit {
        let (f, funcs) = MemberPathFixture()
        let one = f.Import()
        let eight = f.Import()
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let a = Phase5BBody(one, fn).Freeze(verify: true)
            let b = Phase5BBody(eight, fn).Freeze(verify: true)
            @Assert(Phase5BKinds(a, Phase5BEntry(a)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            @Assert(Phase5BKinds(b, Phase5BEntry(b)), [ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF), ExprKindIndex(ExprKind.EXIT)])
            var left = a.ReadBlock(Phase5BEntry(a)).firstExpr
            var right = b.ReadBlock(Phase5BEntry(b)).firstExpr
            for (_ in 0..3) {
                @Expect(ArenaExprWords(a, left), [0u64, 1u64])
                @Expect(ArenaExprWords(a, left), ArenaExprWords(b, right))
                @Expect(left, right)
                @Expect(a.ReadExpr(left).result, b.ReadExpr(right).result)
                left = a.ReadLink(left).next
                right = b.ReadLink(right).next
            }
        }
    }

    @TestCase
    public func memberPathsAfterCR01RoundTripResolveGenericNestedFieldsAcrossWorkers(): Unit {
        let (f, funcs) = MemberPathFixture()
        let legacy = f.Import()
        let wire = legacy.ToWirePackage()
        let decodedOne = Phase5BRoundTrip(wire)
        let decodedEight = Phase5BRoundTrip(wire)
        let one = ChirArenaPackage.BuildFromWirePackage(decodedOne)
        let eight = ChirArenaPackage.BuildFromWirePackage(decodedEight)
        ArenaUpdateMemberVarPath().RunOnPackage(legacy)
        ArenaUpdateMemberVarPath().RunOnPackage(one)
        ArenaUpdateMemberVarPath().RunOnPackage(eight, jobs: 8)
        for (fn in funcs) {
            let expected = Phase5BBody(legacy, fn).Freeze(verify: true)
            let left = Phase5BFunctionNamed(decodedOne, fn.GetIdentifierWithoutPrefix()).Freeze(verify: true)
            let right = Phase5BFunctionNamed(decodedEight, fn.GetIdentifierWithoutPrefix()).Freeze(verify: true)
            @Expect(Phase5BKinds(left, Phase5BEntry(left)), Phase5BKinds(expected, Phase5BEntry(expected)))
            @Expect(Phase5BKinds(right, Phase5BEntry(right)), Phase5BKinds(expected, Phase5BEntry(expected)))
            var a = left.ReadBlock(Phase5BEntry(left)).firstExpr
            var b = right.ReadBlock(Phase5BEntry(right)).firstExpr
            for (_ in 0..3) {
                @Expect(ArenaExprWords(left, a), [0u64, 1u64])
                @Expect(ArenaExprWords(right, b), ArenaExprWords(left, a))
                @Expect(a, b)
                @Expect(left.ReadExpr(a).result, right.ReadExpr(b).result)
                a = left.ReadLink(a).next
                b = right.ReadLink(b).next
            }
        }
    }

    @TestCase
    public func flattenRangesAndIteratorsPreserveLoopControlFlow(): Unit {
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
        let parts = ArrayList<Array<BlockId>>()
        for (fn in funcs) {
            let body = Phase5BBody(arena, fn)
            let loop = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let groups = body.OwnedGroups(loop)
            parts.add(Array<BlockId>(3, { i => body.ReadGroup(body.IdAt(groups, UInt32(i))).entry }))
        }
        ArenaFlatForIn().RunOnPackage(arena, jobs: 3)
        for (i in 0..funcs.size) {
            let reader = Phase5BBody(arena, funcs[i]).Freeze(verify: true)
            let body = parts[i][0]
            let latch = parts[i][1]
            let cond = parts[i][2]
            let entry = Phase5BEntry(reader)
            let first = [cond, latch, body][i]
            @Expect(Phase5BSuccessor(reader, entry, 0), first)
            let test = Phase5BSuccessor(reader, if (i == 1) { body } else { cond }, 0)
            @Expect(Phase5BKinds(reader, test), [ExprKindIndex(ExprKind.LOAD), ExprKindIndex(ExprKind.BRANCH)])
            @Expect(Phase5BSuccessor(reader, test, 0), if (i == 2) { latch } else { body })
            let done = Phase5BSuccessor(reader, test, 1)
            @Expect(Phase5BKinds(reader, done), [ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.EXIT)])
            @Expect(Phase5BSuccessor(reader, latch, 0), if (i == 2) { body } else { cond })
            if (i == 1) { @Expect(Phase5BSuccessor(reader, cond, 0), body) }
            else { @Expect(Phase5BSuccessor(reader, body, 0), if (i == 0) { latch } else { cond }) }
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
        ArenaMarkClassHasInited().RunOnPackage(arena, jobs: 2)
        let row = arena.typeArena.ReadDefinition(arena.typeArena.ImportDefinition(def))
        @Assert(row.members.len, 1u32)
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(row.members, 0))
        @Expect(arena.typeArena.ReadString(member.name), HAS_INITED_IDENT)
        let constructed = Phase5BBody(arena, ctor).Freeze(verify: true)
        let finalized = Phase5BBody(arena, finalizer).Freeze(verify: true)
        @Expect(Phase5BKinds(constructed, Phase5BEntry(constructed)).contains(ExprKindIndex(ExprKind.STORE_ELEMENT_BY_NAME)))
        @Expect(Phase5BKinds(finalized, Phase5BEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func hasInitedSkipsBodylessConstructorsAndFinalizers(): Unit {
        let f = Phase5BFixture()
        let def = f.b.CreateClassDef(f.pkg.GetName(), "BodylessResource")
        f.pkg.AddClass(def)
        let ty = f.c.GetClassTy(def, ArrayList<Type>())
        def.SetType(ty)
        let receiver = f.c.GetRefTy(ty)
        let ctorSig = f.c.GetFuncTy(ArrayList<Type>([receiver]), receiver)
        let emptyCtor = f.b.CreateFunction(ctorSig, "emptyConstruct", srcCodeIdentifier: "emptyConstruct",
            packageName: f.pkg.GetName())
        emptyCtor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        def.AddMethod(emptyCtor)
        let (finalizer, cleanup) = f.Define("bodylessFinalize", parameters: [receiver])
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        def.AddMethod(finalizer)
        f.Exit(cleanup)
        let arena = f.Import()
        let emptyId = arena.typeArena.PreparedFunction(emptyCtor)
        arena.SetBody(emptyId, ChirFuncArena(arena.typeArena, functionId: emptyId))
        @Assert(arena.GetBody(emptyId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
        ArenaMarkClassHasInited().RunOnPackage(arena, jobs: 2)
        @Expect(arena.GetBody(emptyId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
        let finalized = Phase5BBody(arena, finalizer).Freeze(verify: true)
        @Expect(Phase5BKinds(finalized, Phase5BEntry(finalized)).contains(ExprKindIndex(ExprKind.GET_ELEMENT_BY_NAME)))
    }

    @TestCase
    public func noSideEffectWhitelistUsesImportedDeclarations(): Unit {
        let f = Phase5BFixture()
        let float = f.c.GetFloat64Ty()
        let signature = f.c.GetFuncTy(ArrayList<Type>([float]), float)
        let pure = f.b.CreateFunction(signature, "round", srcCodeIdentifier: "round", packageName: "std.math")
        pure.EnableAttr(Attribute.IMPORTED)
        let impure = f.b.CreateFunction(signature, "roundOther", srcCodeIdentifier: "round", packageName: "phase5b")
        impure.EnableAttr(Attribute.IMPORTED)
        let arena = f.Import()
        @Expect(ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: 2), 1)
        let types = arena.typeArena
        @Expect((types.ReadFunction(types.PreparedFunction(pure)).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, true)
        @Expect((types.ReadFunction(types.PreparedFunction(impure)).attrBits & ArenaAttr(Attribute.NO_SIDE_EFFECT)) != 0, false)
        @Expect(ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: 2), 0)
    }

    @TestCase
    public func ordinaryBodyStaysFrozenThroughBoxingAndRegionPasses(): Unit {
        let f = Phase5BFixture()
        let box = f.c.GetRefTy(f.c.GetBoxTy(f.c.GetInt64Ty()))
        let (fn, entry) = f.Define("ordinary", parameters: [box])
        f.Exit(entry)
        let arena = f.Import()
        @Assert(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena,
            arena.typeArena.PreparedType(box)), TypeKind.TYPE_BOXTYPE))
        let body = Phase5BBody(arena, fn)
        body.Freeze(verify: true)
        let types = arena.typeArena.TypeCount()
        let exit = body.ReadBlock(Phase5BEntry(body)).lastExpr
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaThrows<IllegalStateException>({ => let _ = body.SetExprLocation(exit, 0) }))
        @Expect(arena.typeArena.TypeCount(), types)
        @Expect(ArenaKind(body, exit), ExprKind.EXIT)
    }

    @TestCase
    public func regionPassFlattensAnExclaveWithoutModalTypes(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("ordinaryExclave")
        let exclave = f.b.CreateExclave(entry)
        entry.AppendExpression(exclave)
        let group = f.b.CreateBlockGroup(fn)
        exclave.AppendBlockGroup(group)
        let nested = f.b.CreateBlock(group)
        group.SetEntryBlock(nested)
        f.Exit(nested)
        let arena = f.Import()
        let body = Phase5BBody(arena, fn)
        let first = Phase5BEntry(body)
        @Assert(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.EXCLAVE)
        ArenaSetMemRegion().RunOnPackage(arena, jobs: 2)
        @Expect(ArenaKind(body, body.ReadBlock(first).lastExpr), ExprKind.GOTO)
        body.Freeze(verify: true)
    }

    @TestCase
    public func recursiveStructFieldBoxesAndUnboxes(): Unit {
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
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 2)
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        let rewritten = Phase5BKinds(body, Phase5BEntry(body))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.BOX)))
        @Expect(rewritten.contains(ExprKindIndex(ExprKind.UNBOX_TO_VALUE)))
        let defInfo = arena.typeArena.ReadDefinition(arena.typeArena.ImportDefinition(def))
        let member = arena.typeArena.ReadMember(arena.typeArena.DeclarationIdAt(defInfo.members, 0))
        @Expect(ArenaTypeIs(arena.typeArena, ArenaStripRefs(arena.typeArena, member.typeId), TypeKind.TYPE_BOXTYPE), true)
    }

    @TestCase
    public func wave5dRecursiveEnumTupleBoxesPayload(): Unit {
        let f = Phase5BFixture()
        let def = f.b.CreateEnumDef(f.pkg.GetName(), "RecursiveTuple")
        f.pkg.AddEnum(def)
        let ty = f.c.GetEnumTy(def, ArrayList<Type>())
        def.SetType(ty)
        let payload = ArrayList<Type>([ty])
        def.AddCtor(EnumCtorInfo("Next", payload, funcType: Some(f.c.GetFuncTy(payload, ty))))
        let (fn, block) = f.Define("constructRecursiveTuple", parameters: [ty])
        let tag = f.b.CreateConstant(f.c.GetUInt32Ty(), IntLiteral(0), block)
        block.AppendExpression(tag)
        block.AppendExpression(f.b.CreateTuple(ty, ArrayList<Value>([tag.GetResult().getOrThrow(), fn.GetParam(0)]), block))
        f.Exit(block)
        let arena = f.Import()
        ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: 8)
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.BOX),
            ExprKindIndex(ExprKind.TUPLE), ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeHandlesRawArrayElementAccessWithoutCrashing(): Unit {
        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()
        let raw = f.c.GetRawArrayTy(int)
        let va = f.c.GetVArrayTy(int, 2)
        let tuple = f.c.GetTupleTy(ArrayList<Type>([int, va]))
        let recursive = f.b.CreateStructDef(f.pkg.GetName(), "RecursiveArrayItem")
        f.pkg.AddStruct(recursive)
        let item = f.c.GetStructTy(recursive, ArrayList<Type>())
        recursive.SetType(item)
        recursive.AddInstanceVar(MemberVarInfo("child", item))
        let (fn, entry) = f.Define("arrayElements", parameters: [f.c.GetRefTy(raw), tuple,
            f.c.GetRefTy(f.c.GetRawArrayTy(item)), item])
        let path = ArrayList<UInt64>([0])
        let number = f.Number(entry, 17)
        entry.AppendExpression(f.b.CreateGetElementRef(f.c.GetRefTy(int), fn.GetParam(0), path, entry))
        entry.AppendExpression(f.b.CreateStoreElementRef(number, fn.GetParam(0), path, entry))
        entry.AppendExpression(f.b.CreateField(int, fn.GetParam(1), ArrayList<UInt64>([1, 0]), entry))
        entry.AppendExpression(f.b.CreateStoreElementRef(fn.GetParam(3), fn.GetParam(2), ArrayList<UInt64>([0, 0]), entry))
        f.Exit(entry)
        let arena = f.Import()
        ArenaBoxRecursionValueType().RunOnPackage(arena)
        let body = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [
            ExprKindIndex(ExprKind.CONSTANT), ExprKindIndex(ExprKind.GET_ELEMENT_REF), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.FIELD), ExprKindIndex(ExprKind.BOX), ExprKindIndex(ExprKind.STORE_ELEMENT_REF),
            ExprKindIndex(ExprKind.EXIT)
        ])
    }

    @TestCase
    public func boxRecursionValueTypeMayHaveBoxHandlesNonBoxedAndGenericBoxedStructs(): Unit {
        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()

        // Recursive enum populates boxedDefs so RunOnPackage visits function bodies.
        let tree = f.b.CreateEnumDef(f.pkg.GetName(), "Tree")
        f.pkg.AddEnum(tree)
        let treeTy = f.c.GetEnumTy(tree, ArrayList<Type>())
        tree.SetType(treeTy)
        let leafArgs = ArrayList<Type>()
        tree.AddCtor(EnumCtorInfo("Leaf", leafArgs, funcType: Some(f.c.GetFuncTy(leafArgs, treeTy))))
        let nodeArgs = ArrayList<Type>([int, treeTy, treeTy])
        tree.AddCtor(EnumCtorInfo("Node", nodeArgs, funcType: Some(f.c.GetFuncTy(nodeArgs, treeTy))))

        // Plain non-recursive struct: not in boxedDefs, HasBox must return false without OOB.
        let plain = f.b.CreateStructDef(f.pkg.GetName(), "Plain")
        f.pkg.AddStruct(plain)
        let plainTy = f.c.GetStructTy(plain, ArrayList<Type>())
        plain.SetType(plainTy)
        plain.AddInstanceVar(MemberVarInfo("value", int))

        // Generic struct instantiated with Ref<Box<Int64>>: defId not in boxedDefs,
        // so MayHaveBox relies on HasBox(types, ty) returning true to unbox FIELD.
        let t = f.c.GetGenericTy("T")
        let holder = f.b.CreateStructDef(f.pkg.GetName(), "BoxHolder")
        f.pkg.AddStruct(holder)
        holder.EnableAttr(Attribute.GENERIC)
        holder.AddGenericTypeParam(t)
        holder.SetType(f.c.GetStructTy(holder, ArrayList<Type>([t])))
        holder.AddInstanceVar(MemberVarInfo("item", t))
        let boxedHolderTy = f.c.GetStructTy(holder, ArrayList<Type>([f.c.GetRefTy(f.c.GetBoxTy(int))]))

        let funcs = ArrayList<Function>()
        for (i in 0..8) {
            let (fn, entry) = f.Define("readFields_${i}", parameters: [plainTy, boxedHolderTy])
            let plainField = f.b.CreateField(int, fn.GetParam(0), ArrayList<UInt64>([0]), entry)
            entry.AppendExpression(plainField)
            let boxedField = f.b.CreateField(int, fn.GetParam(1), ArrayList<UInt64>([0]), entry)
            entry.AppendExpression(boxedField)
            entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), plainField.GetResult().getOrThrow(), "plain", entry))
            entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), boxedField.GetResult().getOrThrow(), "boxed", entry))
            f.Exit(entry)
            funcs.add(fn)
        }

        let one = f.Import()
        let eight = f.Import()
        ArenaBoxRecursionValueType().RunOnPackage(one, jobs: 1)
        ArenaBoxRecursionValueType().RunOnPackage(eight, jobs: 8)
        let expected = [
            ExprKindIndex(ExprKind.FIELD),
            ExprKindIndex(ExprKind.FIELD),
            ExprKindIndex(ExprKind.UNBOX_TO_VALUE),
            ExprKindIndex(ExprKind.DEBUGEXPR),
            ExprKindIndex(ExprKind.DEBUGEXPR),
            ExprKindIndex(ExprKind.EXIT)
        ]
        for (fn in funcs) {
            let a = Phase5BBody(one, fn).Freeze(verify: true)
            let b = Phase5BBody(eight, fn).Freeze(verify: true)
            @Expect(Phase5BKinds(a, Phase5BEntry(a)), expected)
            @Expect(Phase5BKinds(b, Phase5BEntry(b)), expected)
        }
    }

    @TestCase
    public func modalCallsOpenAndCloseRegions(): Unit {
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
        ArenaSetMemRegion().RunOnPackage(arena)
        let a = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(a, Phase5BEntry(a)), [ExprKindIndex(ExprKind.START_REGION), ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.END_REGION), ExprKindIndex(ExprKind.EXIT)])
        @Expect(ArenaExprKind(a.ReadExpr(a.ReadBlock(Phase5BEntry(a)).firstExpr).kind), ExprKind.START_REGION)
    }

    @TestCase
    public func vtableUpdateResolvesVirtualOffset(): Unit {
        let f = Phase5BFixture()
        let cls = f.b.CreateClassDef(f.pkg.GetName(), "Dispatch")
        f.pkg.AddClass(cls)
        let ty = f.c.GetClassTy(cls, ArrayList<Type>())
        cls.SetType(ty)
        cls.EnableAttr(Attribute.VIRTUAL)
        let ref = f.c.GetRefTy(ty)
        let (method, entry) = f.Define("target", parameters: [ref])
        f.Exit(entry)
        method.EnableAttr(Attribute.VIRTUAL)
        method.EnableAttr(Attribute.PUBLIC)
        cls.AddMethod(method)
        let (host, block) = f.Define("callVirtual", parameters: [ref])
        let invoke = f.b.CreateInvoke(f.c.GetUnitTy(),
            InvokeCallContext(method, host.GetParam(0), FuncCallContext(thisType: Some(ref))), block)
        block.AppendExpression(invoke)
        f.Exit(block)
        let arena = f.Import()
        let pass = ArenaVTable(arena)
        pass.CreateDeclarationTables(arena.definitions, 8)
        pass.UpdateFuncCall()
        let body = Phase5BBody(arena, host).Freeze(verify: true)
        let expr = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let payload = ArenaExprWords(body, expr)
        @Expect(payload[3], 1u64)
        @Expect(payload[4], 0u64)
    }

    private func GenericVTableInterface(f: Phase5BFixture, name: String): (ClassType, GenericType) {
        let def = f.b.CreateClassDef(f.pkg.GetName(), name, name, isClass: false)
        f.pkg.AddClass(def)
        let param = f.c.GetGenericTy(name + "_T", "T")
        def.AddGenericTypeParam(param)
        def.EnableAttr(Attribute.GENERIC)
        let ty = f.c.GetClassTy(def, ArrayList<Type>([param]))
        def.SetType(ty)
        (ty, param)
    }

    private func VTableTestMethod(f: Phase5BFixture, owner: ClassType, name: String, symbol: String, param: Type,
        modal!: ModalInfo = ModalInfo(), abstractMethod!: Bool = false): Function {
        let receiver = f.c.GetRefTy(f.b.WithModal(owner, modal))
        let sig = f.c.GetFuncTy(ArrayList<Type>([receiver, param]), f.c.GetBoolTy())
        let method = f.b.CreateFunction(sig, symbol, srcCodeIdentifier: name)
        method.EnableAttr(Attribute.PUBLIC)
        if (abstractMethod) { method.EnableAttr(Attribute.ABSTRACT) }
        owner.GetClassDef().AddMethod(method)
        method
    }

    private func VTableImplementations(types: ChirTypeArena, owner: ClassType, parent: ClassType): Array<FuncId> {
        let def = types.ReadDefinition(types.ImportDefinition(owner.GetClassDef()))
        let parentId = types.ImportType(parent)
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            if (table.parent == parentId) {
                return Array<FuncId>(Int64(table.methods.len), { j =>
                    types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(j))).implementation
                })
            }
        }
        []
    }

    @TestCase
    public func modalGenericOperatorsReuseEqualAndNotEqualSlots(): Unit {
        let f = Phase5BFixture()
        let (equal, equalT) = GenericVTableInterface(f, "Equal")
        let (notEqual, notEqualT) = GenericVTableInterface(f, "NotEqual")
        let (equatable, equatableT) = GenericVTableInterface(f, "Equatable")
        let (comparable, comparableT) = GenericVTableInterface(f, "Comparable")
        let inheritedEqual = f.c.GetClassTy(equal.GetClassDef(), ArrayList<Type>([comparableT]))
        let inheritedNotEqual = f.c.GetClassTy(notEqual.GetClassDef(), ArrayList<Type>([equatableT]))
        comparable.GetClassDef().AddImplementedInterfaceTy(inheritedEqual)
        equatable.GetClassDef().AddImplementedInterfaceTy(inheritedNotEqual)

        let modes = [ModalInfo(), ModalInfo(CHIRMode.MUST), ModalInfo(CHIRMode.MAYBE)]
        let equalMethods = ArrayList<Function>()
        let equatableMethods = ArrayList<Function>()
        for (i in 0..modes.size) {
            let mode = modes[i]
            let suffix = i.toString()
            equalMethods.add(VTableTestMethod(f, equal, "==", "equal" + suffix, f.b.WithModal(equalT, mode),
                modal: mode, abstractMethod: true))
            VTableTestMethod(f, notEqual, "!=", "notEqual" + suffix, f.b.WithModal(notEqualT, mode),
                modal: mode, abstractMethod: true)
            equatableMethods.add(VTableTestMethod(f, equatable, "!=", "equatable" + suffix,
                f.b.WithModal(equatableT, mode), modal: mode))
            VTableTestMethod(f, comparable, "<", "less" + suffix, f.b.WithModal(comparableT, mode),
                modal: mode, abstractMethod: true)
            VTableTestMethod(f, comparable, ">", "greater" + suffix, f.b.WithModal(comparableT, mode),
                modal: mode, abstractMethod: true)
        }
        let localT = f.b.WithModal(comparableT, modes[2])
        let equalMaybe = VTableTestMethod(f, comparable, "==", "comparableEqual", localT, modal: modes[2])

        let pkg = f.Import()
        let types = pkg.typeArena
        let imported = types.ReadType(types.ImportType(localT))
        let plain = types.ReadType(types.ImportType(comparableT))
        @Assert(imported.binderId != plain.binderId)
        @Assert(imported.nameId, plain.nameId)
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)

        @Expect(VTableImplementations(types, comparable, comparable).size, 6)
        @Expect(VTableImplementations(types, comparable, inheritedEqual),
            [types.PreparedFunction(equalMethods[0]), types.PreparedFunction(equalMethods[1]),
                types.PreparedFunction(equalMaybe)])
        @Expect(VTableImplementations(types, equatable, equatable).size, 0)
        @Expect(VTableImplementations(types, equatable, inheritedNotEqual),
            equatableMethods.toArray().map({ method => types.PreparedFunction(method) }))
    }

    @TestCase
    public func nestedModalGenericOverridesKeepDistinctOverloads(): Unit {
        let f = Phase5BFixture()
        let (base, baseT) = GenericVTableInterface(f, "NestedBase")
        let (child, childT) = GenericVTableInterface(f, "NestedChild")
        let inherited = f.c.GetClassTy(base.GetClassDef(), ArrayList<Type>([childT]))
        child.GetClassDef().AddImplementedInterfaceTy(inherited)
        let option = f.b.CreateEnumDef(f.pkg.GetName(), "Option")
        f.pkg.AddEnum(option)
        let optionT = f.c.GetGenericTy("Option_T", "T")
        option.AddGenericTypeParam(optionT)
        option.SetType(f.c.GetEnumTy(option, ArrayList<Type>([optionT])))
        let nested = { ty: Type =>
            f.c.GetTupleTy(ArrayList<Type>([f.c.GetEnumTy(option, ArrayList<Type>([ty])), f.c.GetRawArrayTy(ty),
                f.c.GetFuncTy(ArrayList<Type>([ty]), f.c.GetBoolTy()), f.c.GetRefTy(ty), f.c.GetBoxTy(ty)]))
        }
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let declared = nested(f.b.WithModal(baseT, maybe))
        let local = f.b.WithModal(childT, maybe)
        let other = f.c.GetGenericTy("NestedChild_U", "U", modal: maybe)
        let names = ["same", "must", "plain", "otherName"]
        let params: Array<Type> = [nested(local), nested(f.b.WithModal(childT, ModalInfo(CHIRMode.MUST))),
            nested(childT), nested(other)]
        let originals = ArrayList<Function>()
        let overrides = ArrayList<Function>()
        for (i in 0..names.size) {
            let name = names[i]
            originals.add(VTableTestMethod(f, base, name, "base_" + name, declared, abstractMethod: true))
            overrides.add(VTableTestMethod(f, child, name, "child_" + name, params[i]))
        }

        let pkg = f.Import()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let own = VTableImplementations(types, child, child)
        let inheritedMethods = VTableImplementations(types, child, inherited)
        @Assert(inheritedMethods.size, names.size)
        @Expect(inheritedMethods[0], types.PreparedFunction(overrides[0]))
        @Expect(!own.contains(types.PreparedFunction(overrides[0])))
        for (i in 1..names.size) {
            @Expect(inheritedMethods[i], types.PreparedFunction(originals[i]))
            @Expect(own.contains(types.PreparedFunction(overrides[i])))
        }
    }

    @TestCase
    public func genericOverrideThroughInterfaceExtendKeepsOffsetAndSourceAbi(): Unit {
        let compile = { jobs: Int64 =>
            let f = Phase5BFixture()
            let api = f.b.CreateClassDef(f.pkg.GetName(), "_CN3ApiE", "Api", isClass: false)
            f.pkg.AddClass(api)
            let t = f.c.GetGenericTy("Api_T", "T")
            api.AddGenericTypeParam(t)
            api.EnableAttr(Attribute.GENERIC)
            let apiType = f.c.GetClassTy(api, ArrayList<Type>([t]))
            api.SetType(apiType)
            let addAbstract = { owner: ClassDef, ty: ClassType, name: String =>
                let signature = f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(ty)]), f.c.GetUnitTy())
                let fn = f.b.CreateFunction(signature, "_CN" + name, srcCodeIdentifier: name)
                fn.EnableAttr(Attribute.ABSTRACT)
                fn.EnableAttr(Attribute.PUBLIC)
                owner.AddMethod(fn)
                fn
            }
            let size = addAbstract(api, apiType, "size")
            let u = f.c.GetGenericTy("Api_map_U", "U")
            let sig = f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(apiType), t, u]), t)
            let raw = f.b.CreateFunction(sig, "_CN3Api3mapH", srcCodeIdentifier: "map",
                genericTypeParams: ArrayList<GenericType>([u]))
            raw.EnableAttr(Attribute.ABSTRACT)
            raw.EnableAttr(Attribute.PUBLIC)
            api.AddMethod(raw)

            let marker = f.b.CreateClassDef(f.pkg.GetName(), "_CN4MarkE", "Mark", isClass: false)
            f.pkg.AddClass(marker)
            let markerType = f.c.GetClassTy(marker, ArrayList<Type>())
            marker.SetType(markerType)
            let enabled = addAbstract(marker, markerType, "enabled")
            let ext = f.b.CreateExtendDef(f.pkg.GetName(), "MarkApi")
            f.pkg.AddExtend(ext)
            ext.SetExtendedType(markerType)
            let int = f.c.GetInt64Ty()
            let concreteApi = f.c.GetClassTy(api, ArrayList<Type>([int]))
            ext.AddImplementedInterfaceTy(concreteApi)
            let child = f.b.CreateClassDef(f.pkg.GetName(), "_CN5ChildE")
            f.pkg.AddClass(child)
            let childType = f.c.GetClassTy(child, ArrayList<Type>())
            child.SetType(childType)
            child.AddImplementedInterfaceTy(markerType)
            let v = f.c.GetGenericTy("Child_map_V", "V")
            let (impl, block) = f.Define("_CN3mapH", parameters: [f.c.GetRefTy(childType), int, v], result: int)
            impl.SetSrcCodeIdentifier("map")
            impl.AddGenericTypeParam(v)
            impl.EnableAttr(Attribute.PUBLIC)
            child.AddMethod(impl)
            f.Exit(block)
            let pkg = f.Import()
            let types = pkg.typeArena
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            let childId = types.ImportDefinition(child)
            let readSlot = { =>
                let def = types.ReadDefinition(childId)
                @Assert(def.vtables.len, 2u32)
                let apiTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
                @Assert(apiTable.parent, types.ImportType(concreteApi))
                @Assert(apiTable.methods.len, 2u32)
                let first = types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 0))
                @Expect(first.implementation, types.PreparedFunction(size))
                let markerTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 1))
                @Assert(markerTable.parent, types.ImportType(markerType))
                @Assert(markerTable.methods.len, 1u32)
                let last = types.ReadVirtualMethod(types.DeclarationIdAt(markerTable.methods, 0))
                @Expect(last.implementation, types.PreparedFunction(enabled))
                types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 1))
            }
            let slot = readSlot()
            @Expect(types.ReadString(slot.name), "map")
            @Assert(slot.implementation, types.PreparedFunction(impl))
            @Expect(slot.parent, types.ImportType(childType))
            @Expect(slot.returnType, types.ImportType(int))
            @Expect(types.TypeArgument(slot.signature, 1), types.ImportType(int))
            @Expect(types.DeclarationIdAt(slot.genericParams, 0), types.ImportType(u))
            @Expect((types.ReadFunction(slot.implementation).attrBits & ArenaAttr(Attribute.FINAL)) != 0)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            @Expect(child.GetVTableIfPresent().isNone())
            let wire = ArenaTestWireBytes(pkg)
            SyncArenaDeclarationsToColdPackage(pkg, f.pkg, f.b)
            @Expect(child.GetVTableIfPresent().isNone())
            let wrappedSlot = readSlot()
            @Expect(types.ReadString(wrappedSlot.name), "map")
            let wrapper = types.ReadFunction(wrappedSlot.implementation)
            @Expect(types.ReadString(wrapper.name), "@_CVN3mapH$N5ChildE$CN3ApiEl")
            @Expect(wrapper.sourceSignature, types.ImportType(sig))
            @Expect(wrapper.genericParams.len, 1u32)
            let shell = f.pkg.TryGetGlobalFunc(types.ReadString(wrapper.name)).getOrThrow()
            @Expect(shell.GetOverrideSrcFuncType().getOrThrow().IsEqual(sig))
            @Expect(refEq(shell.GetWrappedRawMethod().getOrThrow(), impl))
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    private func InterfaceType(f: Phase5BFixture, name: String, packageName: String): ClassType {
        let def = f.b.CreateClassDef(packageName, name, name, isClass: false)
        f.pkg.AddClass(def)
        let ty = f.c.GetClassTy(def, ArrayList<Type>())
        def.SetType(ty)
        ty
    }

    // extend<T> Carrier<T> <: Enabled where T <: bound. Observe the Enabled slot on
    // a separate class implementing each Carrier<argument>, through the production pass.
    private func ConditionalExtensionTables(f: Phase5BFixture, bound: Type, arguments: Array<Type>): Array<Bool> {
        let enabled = InterfaceType(f, "Enabled", f.pkg.GetName())
        let sig = f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(enabled)]), f.c.GetUnitTy())
        let method = f.b.CreateFunction(sig, "enabled", srcCodeIdentifier: "enabled")
        f.b.CreateParameter(f.c.GetRefTy(enabled), DebugLocation(), method)
        method.EnableAttr(Attribute.PUBLIC)
        method.EnableAttr(Attribute.ABSTRACT)
        enabled.GetClassDef().AddMethod(method)

        let carrier = f.b.CreateClassDef(f.pkg.GetName(), "Carrier", isClass: false)
        f.pkg.AddClass(carrier)
        let u = f.c.GetGenericTy("Carrier_U", "U")
        carrier.EnableAttr(Attribute.GENERIC)
        carrier.AddGenericTypeParam(u)
        carrier.SetType(f.c.GetClassTy(carrier, ArrayList<Type>([u])))
        let t = f.c.GetGenericTy("Extend_T", "T")
        t.SetUpperBounds(ArrayList<Type>([bound]))
        let ext = f.b.CreateExtendDef(f.pkg.GetName(), "EnabledCarrier")
        ext.EnableAttr(Attribute.GENERIC)
        ext.AddGenericTypeParam(t)
        ext.SetExtendedType(f.c.GetClassTy(carrier, ArrayList<Type>([t])))
        ext.AddImplementedInterfaceTy(enabled)
        f.pkg.AddExtend(ext)
        let children = Array<ClassDef>(arguments.size, { i =>
            let child = f.b.CreateClassDef(f.pkg.GetName(), "Child" + i.toString())
            child.SetType(f.c.GetClassTy(child, ArrayList<Type>()))
            child.AddImplementedInterfaceTy(f.c.GetClassTy(carrier, ArrayList<Type>([arguments[i]])))
            f.pkg.AddClass(child)
            child
        })
        let pkg = ChirArenaPackage.BuildFromWirePackage(Phase5BDecode(CHIRSerializer.Serialize(f.pkg)))
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let defs = HashMap<String, DefSlot>()
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            defs[types.ReadString(def.name)] = def
        }
        let enabledId = defs[enabled.GetClassDef().GetIdentifier()].typeId
        return children.map({ child =>
            let tables = defs[child.GetIdentifier()].vtables
            for (i in 0..tables.len) {
                if (types.ReadVTable(types.DeclarationIdAt(tables, i)).parent == enabledId) { return true }
            }
            false
        })
    }

    @TestCase
    public func conditionalExtensionChecksReferenceInterfaceBoundOnClassesAndValues(): Unit {
        let f = Phase5BFixture()
        let iface = InterfaceType(f, "I", f.pkg.GetName())
        let cls = f.b.CreateClassDef(f.pkg.GetName(), "MyClass")
        f.pkg.AddClass(cls)
        let clsTy = f.c.GetClassTy(cls, ArrayList<Type>())
        cls.SetType(clsTy)
        cls.AddImplementedInterfaceTy(iface)
        let int = f.c.GetInt64Ty()
        let ext = f.b.CreateExtendDef(f.pkg.GetName(), "IntI")
        ext.SetExtendedType(int)
        ext.AddImplementedInterfaceTy(iface)
        f.pkg.AddExtend(ext)
        let generic = f.c.GetGenericTy("Bounded")
        generic.SetUpperBounds(ArrayList<Type>([f.c.GetRefTy(clsTy)]))
        let results = ConditionalExtensionTables(f, f.c.GetRefTy(iface), [
            f.c.GetRefTy(clsTy), int, f.b.WithModal(int, ModalInfo(CHIRMode.MUST)), generic, f.c.GetBoolTy(), iface
        ])
        @Expect(results, [true, true, true, true, false, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceAnyBound(): Unit {
        let f = Phase5BFixture()
        let any = InterfaceType(f, "Any", "std.core")
        f.c.SetAnyTy(any)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(any), [f.c.GetInt64Ty(), f.c.GetRefTy(any), any]),
            [true, true, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceCTypeBound(): Unit {
        let f = Phase5BFixture()
        let ctype = InterfaceType(f, "CType", "std.core")
        let int = f.c.GetInt64Ty()
        let ref = f.c.GetRefTy(int)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(ctype), [int, ref, f.c.GetRefTy(ref)]), [true, true, false])
    }

    @TestCase
    public func conditionalExtensionRejectsUnrelatedGenericBound(): Unit {
        let f = Phase5BFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.GetName())
        let child = InterfaceType(f, "ChildInterface", f.pkg.GetName())
        child.GetClassDef().AddImplementedInterfaceTy(parent)
        let u = f.c.GetGenericTy("U")
        @Expect(ConditionalExtensionTables(f, u, [u, child]), [true, false])
    }

    @TestCase
    public func conditionalExtensionUsesFunctionVarianceInTuplesAndClosureEnvironments(): Unit {
        let f = Phase5BFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.GetName())
        let child = InterfaceType(f, "ChildInterface", f.pkg.GetName())
        child.GetClassDef().AddImplementedInterfaceTy(parent)
        let env = f.b.CreateClassDef(f.pkg.GetName(), "ClosureBase")
        env.Set<IsAutoEnvClass, Bool>(true)
        env.EnableAttr(Attribute.GENERIC)
        env.EnableAttr(Attribute.ABSTRACT)
        f.pkg.AddClass(env)
        let param = f.c.GetGenericTy("Param")
        let ret = f.c.GetGenericTy("Ret")
        env.AddGenericTypeParam(param)
        env.AddGenericTypeParam(ret)
        env.SetType(f.c.GetClassTy(env, ArrayList<Type>([param, ret])))
        let narrow = f.c.GetFuncTy(ArrayList<Type>([child]), parent)
        let wide = f.c.GetFuncTy(ArrayList<Type>([parent]), child)
        let envType = { arg: Type, result: Type =>
            f.c.GetClassTy(env, ArrayList<Type>([arg, f.c.GetTupleTy(ArrayList<Type>([result]))]))
        }
        let narrowEnv = envType(child, narrow)
        let closure = f.b.CreateClassDef(f.pkg.GetName(), "Closure")
        closure.Set<IsAutoEnvClass, Bool>(true)
        let closureTy = f.c.GetClassTy(closure, ArrayList<Type>())
        closure.SetType(closureTy)
        closure.SetSuperClassTy(envType(parent, wide))
        f.pkg.AddClass(closure)
        let wrongParam = f.c.GetFuncTy(ArrayList<Type>([f.c.GetInt64Ty()]), child)
        let cFunc = f.c.GetFuncTy(ArrayList<Type>([parent]), child, isCFunc: true)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(narrowEnv), [
            f.c.GetRefTy(closureTy), f.c.GetRefTy(envType(parent, wrongParam)), f.c.GetRefTy(envType(parent, cFunc)), child
        ]), [true, false, false, false])
    }

    @TestCase
    public func pointerExtensionFindsSiblingRegisteredOnGenericPointer(): Unit {
        let f = Phase5BFixture()
        let iface = f.b.CreateClassDef(f.pkg.GetName(), "_CN4ReadE", isClass: false)
        f.pkg.AddClass(iface)
        let interfaceType = f.c.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(interfaceType)
        let declSig = f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(interfaceType)]), f.c.GetInt64Ty())
        let decl = f.b.CreateFunction(declSig, "_CN4Read4loadH", srcCodeIdentifier: "load")
        decl.EnableAttr(Attribute.PUBLIC)
        decl.EnableAttr(Attribute.ABSTRACT)
        iface.AddMethod(decl)
        let t = f.c.GetGenericTy("Ptr_T", "T")
        let ptrT = f.c.GetCPointerTy(t)
        let sibling = f.b.CreateExtendDef(f.pkg.GetName(), "GenericPtr")
        sibling.EnableAttr(Attribute.GENERIC)
        sibling.AddGenericTypeParam(t)
        sibling.SetExtendedType(ptrT)
        f.pkg.AddExtend(sibling)
        let (load, block) = f.Define("_CN4loadH", parameters: [ptrT], result: f.c.GetInt64Ty())
        load.EnableAttr(Attribute.PUBLIC)
        load.SetSrcCodeIdentifier("load")
        sibling.AddMethod(load)
        f.Exit(block)
        let ext = f.b.CreateExtendDef(f.pkg.GetName(), "IntPtrRead")
        let intPtr = f.c.GetCPointerTy(f.c.GetInt64Ty())
        ext.SetExtendedType(intPtr)
        ext.AddImplementedInterfaceTy(interfaceType)
        f.pkg.AddExtend(ext)

        let pkg = f.Import()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let def = types.ReadDefinition(types.ImportDefinition(ext))
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Assert(table.parent, types.ImportType(interfaceType))
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(slot.implementation, types.PreparedFunction(load))
        @Expect(slot.parent, types.ImportType(intPtr))
    }

    private func VirtualWrapperFixture(extraImplementations!: Int64 = 0): (Phase5BFixture, StructDef, ClassDef) {
        let f = Phase5BFixture()
        let any = f.b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, ArrayList<Type>())
        any.SetType(anyType)
        f.c.SetAnyTy(anyType)
        f.pkg.AddClass(any)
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
        for (i in 0..extraImplementations) {
            let suffix = i.toString()
            let another = f.b.CreateStructDef(f.pkg.GetName(), "_CN7Reader" + suffix + "E")
            f.pkg.AddStruct(another)
            let ty = f.c.GetStructTy(another, ArrayList<Type>())
            another.SetType(ty)
            another.AddImplementedInterfaceTy(baseTy)
            let (implementation, entry) = f.Define("_CN4readH" + suffix, parameters: [ty])
            another.AddMethod(implementation)
            implementation.SetSrcCodeIdentifier("read")
            implementation.EnableAttr(Attribute.PUBLIC)
            f.Exit(entry)
            let sig = implementation.GetFuncType().getOrThrow()
            let table = VTableInDef()
            table.AddNewItemToTypeVTable(baseTy, VirtualMethodInfo(FuncSigInfo(sig, funcName: "read"), implementation,
                implementation.GetAttributeInfo(), sig, ty, f.c.GetUnitTy()))
            another.SetVTable(table)
        }
        return (f, shape, base)
    }

    @TestCase
    public func wave5dWrapperBodiesAndMetadataMatchAcrossJobs(): Unit {
        let compile = { jobs: Int64 =>
            let (f, _, _) = VirtualWrapperFixture(extraImplementations: 7)
            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let first = pkg.typeArena.FunctionCount()
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            @Assert(pkg.typeArena.FunctionCount(), first + 8)
            let wire = ArenaTestWireBytes(pkg)
            SyncArenaDeclarationsToColdPackage(pkg, f.pkg, f.b)
            for (id in first..pkg.typeArena.FunctionCount()) {
                let wrapper = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
                @Expect(Phase5BKinds(wrapper, Phase5BEntry(wrapper)).contains(ExprKindIndex(ExprKind.APPLY)))
                let extra = pkg.wireMetadata.funcs[id]
                @Expect(pkg.typeArena.ReadString(extra.factory), "none")
                let shell = f.pkg.TryGetGlobalFunc(pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name)).getOrThrow()
                @Expect(!shell.GetAnnoInfo().IsAvailable())
                let annotations = Array<UInt8>(Int64(extra.annotations.len), { i =>
                    pkg.wireMetadata.annotations[extra.annotations.start + UInt32(i)].kind
                })
                @Expect(annotations.contains(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD))
                @Expect(annotations.contains(CHIRFB_ANNOTATION_SKIP_CHECK))
            }
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    @TestCase
    public func vtableCreatesArenaWrapperForAbstractInterfaceSlot(): Unit {
        let (f, structDef, interfaceDef) = VirtualWrapperFixture()
        let arena = f.Import()
        ArenaVTable(arena, f.b).CreateWrapperBodies(ArrayList<CustomTypeDef>([interfaceDef, structDef]))
        let types = arena.typeArena
        let row = types.ReadDefinition(types.ImportDefinition(structDef))
        let table = types.ReadVTable(types.DeclarationIdAt(row.vtables, 0))
        let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(method.implementation != ARENA_INVALID_ID)
        @Expect(types.ReadFunction(method.implementation).defined)
        @Expect(row.methods.len, 2u32)
        let body = arena.GetBody(method.implementation).getOrThrow().Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
    }

    @TestCase
    public func vtableWrapperFollowedByCffiDeclarationsRunsWithoutLegacyBodyProbe(): Unit {
        let (f, structDef, interfaceDef) = VirtualWrapperFixture()
        let pkg = f.Import()
        let before = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg, f.b).CreateWrapperBodies(ArrayList<CustomTypeDef>([interfaceDef, structDef]))
        let count = pkg.typeArena.FunctionCount()
        @Assert(count, before + 1)
        let wrapper = pkg.GetBody(before).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(before).name)
        @Assert(f.pkg.TryGetGlobalFunc(name).isNone())
        @Expect(pkg.wireMetadata.funcs[before].factory != ARENA_INVALID_ID)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg, declarations: Some(f.pkg))
        @Expect(ArenaAnnotationChecker(pkg, BasicDiagnosticEngine()).Run(declarations: Some(f.pkg)), true)
        @Expect(pkg.typeArena.FunctionCount(), count)
        @Expect(refEq(pkg.GetBody(before).getOrThrow(), wrapper))
        @Expect(f.pkg.TryGetGlobalFunc(name).isNone())
        @Expect(pkg.wireMetadata.funcs.contains(before))
    }

    @TestCase
    public func vtableWrapperFollowedBySetMemRegionSucceedsWithoutBodyProbe(): Unit {
        let (f, structDef, interfaceDef) = VirtualWrapperFixture()
        let pkg = f.Import()
        let id = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg, f.b).CreateWrapperBodies(ArrayList<CustomTypeDef>([interfaceDef, structDef]))
        let wrapper = pkg.GetBody(id).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name)
        @Assert(f.pkg.TryGetGlobalFunc(name).isNone())
        let extra = pkg.wireMetadata.funcs[id]
        let annotation = pkg.wireMetadata.annotations[extra.annotations.start]
        @Assert(annotation.kind, CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD)
        let completed = try {
            ArenaSetMemRegion().RunOnPackage(pkg)
            true
        } catch (_: Exception) { false }
        @Assert(completed)
        @Expect(pkg.typeArena.FunctionCount(), id + 1)
        @Expect(refEq(pkg.GetBody(id).getOrThrow(), wrapper))
        wrapper.Freeze(verify: true)
        @Expect(f.pkg.TryGetGlobalFunc(name).isNone())
    }

    @TestCase
    public func mutWrapperDispatchesInstantiatedApplyAndTryApplyAndWritesBackFields(): Unit {
        let f = Phase5BFixture()
        let any = f.b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, ArrayList<Type>())
        any.SetType(anyType)
        f.c.SetAnyTy(anyType)
        f.pkg.AddClass(any)
        let iface = f.b.CreateClassDef(f.pkg.GetName(), "_CN7MutableE", "Mutable", isClass: false)
        f.pkg.AddClass(iface)
        let ifaceType = f.c.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(ifaceType)
        let shape = f.b.CreateStructDef(f.pkg.GetName(), "_CN5ShapeE")
        f.pkg.AddStruct(shape)
        let t = f.c.GetGenericTy("T")
        shape.AddGenericTypeParam(t)
        let self = f.c.GetStructTy(shape, ArrayList<Type>([t]))
        shape.SetType(self)
        shape.AddInstanceVar(MemberVarInfo("value", t))
        shape.AddImplementedInterfaceTy(ifaceType)
        let (raw, rawEntry) = f.Define("_CN6updateHv", parameters: [f.c.GetRefTy(ifaceType)])
        iface.AddMethod(raw)
        raw.SetSrcCodeIdentifier("update")
        raw.EnableAttr(Attribute.MUT)
        raw.EnableAttr(Attribute.VIRTUAL)
        raw.EnableAttr(Attribute.PUBLIC)
        raw.EnableAttr(Attribute.CONST)
        let replacement = f.Number(rawEntry, 99)
        rawEntry.AppendExpression(f.b.CreateStoreElementRef(replacement, raw.GetParam(0),
            ArrayList<UInt64>([0, 0]), rawEntry))
        f.Exit(rawEntry)
        let concrete = f.c.GetRefTy(f.c.GetStructTy(shape, ArrayList<Type>([f.c.GetInt64Ty()])))
        let (host, entry) = f.Define("callInstantiatedMut", parameters: [concrete])
        let call = FuncCallContext(args: ArrayList<Value>([host.GetParam(0)]), thisType: Some(concrete))
        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), raw, call, entry))
        let group = host.GetBody().getOrThrow()
        let success = f.b.CreateBlock(group)
        let failure = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), raw, call, success, failure, entry))
        f.Exit(success)
        f.Exit(failure)
        let (runner, runBlock) = f.Define("observeMutWriteback")
        runner.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        runner.EnableAttr(Attribute.CONST)
        let observed = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), "observed")
        observed.EnableAttr(Attribute.CONST)
        observed.SetInitFunc(runner)
        let object = f.b.CreateAllocate(concrete, concrete.GetBaseType(), runBlock)
        runBlock.AppendExpression(object)
        let place = object.GetResult().getOrThrow()
        let path = ArrayList<UInt64>([0])
        runBlock.AppendExpression(f.b.CreateStoreElementRef(f.Number(runBlock, 7), place, path, runBlock))
        runBlock.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), raw,
            FuncCallContext(args: ArrayList<Value>([place]), thisType: Some(concrete)), runBlock))
        let address = f.b.CreateGetElementRef(f.c.GetRefTy(f.c.GetInt64Ty()), place, path, runBlock)
        runBlock.AppendExpression(address)
        let loaded = f.b.CreateLoad(f.c.GetInt64Ty(), address.GetResult().getOrThrow(), runBlock)
        runBlock.AppendExpression(loaded)
        runBlock.AppendExpression(f.b.CreateStore(loaded.GetResult().getOrThrow(), observed, runBlock))
        f.Exit(runBlock)
        let pkg = f.Import()
        let pass = ArenaVTable(pkg, f.b)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: 8)
        let types = pkg.typeArena
        let shapeRow = types.ReadDefinition(types.ImportDefinition(shape))
        @Assert(shapeRow.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(shapeRow.vtables, 0))
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(types.ReadString(slot.name), "update")
        @Expect(types.ReadString(types.ReadFunction(slot.implementation).name), "@_CVN6updateHv$N5ShapeE$CN7MutableE")
        pass.UpdateFuncCall(jobs: 8)
        let body = Phase5BBody(pkg, host).Freeze(verify: true)
        let first = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let second = body.ReadLink(first).next
        let wrapper = body.ReadValue(body.Operand(first, 0)).meta
        @Expect(types.ReadString(types.ReadFunction(wrapper).name), "@_CMN6updateHv$N5ShapeE$CN7MutableE")
        @Expect(body.ReadValue(body.Operand(second, 0)).meta, wrapper)
        let wrapped = pkg.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        let root = wrapped.ReadGroup(wrapped.RootGroup())
        let receiver = wrapped.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        let write = wrapped.ReadLink(wrapped.ReadBlock(root.entry).lastExpr).prev
        @Assert(ArenaExprKind(wrapped.ReadExpr(write).kind), ExprKind.STORE_ELEMENT_REF)
        @Expect(wrapped.Operand(write, 1), receiver)
        @Expect(ArenaExprWords(wrapped, write), [0u64])
        let projected = wrapped.ReadValue(wrapped.Operand(write, 0)).defExpr
        @Expect(ArenaExprKind(wrapped.ReadExpr(projected).kind), ExprKind.FIELD)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(observed))
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 99u64)
    }

    @TestCase
    public func overflowOperatorWrappersKeepInternalLinkageAcrossCR01(): Unit {
        let f = Phase5BFixture()
        let iface = f.b.CreateClassDef(f.pkg.GetName(), "_CN7NumericE", "Numeric", isClass: false)
        f.pkg.AddClass(iface)
        let ifaceType = f.c.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(ifaceType)
        let int = f.c.GetInt64Ty()
        let raw = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([f.c.GetRefTy(ifaceType), int]), int),
            "_CN3addHll", srcCodeIdentifier: "+", packageName: f.pkg.GetName())
        iface.AddMethod(raw)
        raw.EnableAttr(Attribute.ABSTRACT)
        raw.EnableAttr(Attribute.OPERATOR)
        let ext = f.b.CreateExtendDef(f.pkg.GetName(), "NumericInt64")
        f.pkg.AddExtend(ext)
        ext.SetExtendedType(int)
        ext.AddImplementedInterfaceTy(ifaceType)
        raw.EnableAttr(Attribute.PUBLIC)
        let pkg = f.Import()
        // CR01 permits an ExtendDef with only extendedType populated.
        let extId = pkg.typeArena.ImportDefinition(ext)
        var extRow = pkg.typeArena.ReadDefinition(extId)
        extRow.typeId = ARENA_INVALID_ID
        pkg.typeArena.SetDefinition(extId, extRow)
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.UpdateOperatorVirFunc()
        let types = pkg.typeArena
        let def = types.ReadDefinition(extId)
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Expect(table.parent, types.ImportType(ifaceType))
        @Assert(table.methods.len, 3u32)
        let prefixes = ["%", "&", "~"]
        for (i in 0..prefixes.size) {
            let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(i)))
            @Expect(types.ReadString(method.name), prefixes[i] + "+")
            @Expect(types.ReadString(types.ReadFunction(method.implementation).name), "@_CO" + prefixes[i] + "plHll")
            @Assert(method.parent, types.ImportType(int))
        }
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        let strategies = HashSet<UInt64>()
        for (body in decoded.functions) {
            let row = decoded.types.ReadFunction(body.FunctionId())
            if (!row.defined || (row.attrBits & ArenaAttr(Attribute.OPERATOR)) == 0) { continue }
            @Expect(row.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
            @Expect(row.sourceSignature, ARENA_INVALID_ID)
            let op = body.ReadLink(body.ReadBlock(Phase5BEntry(body)).firstExpr).next
            @Expect(ArenaExprKind(body.ReadExpr(op).kind), ExprKind.ADD)
            strategies.add(body.WordAt(body.Payload(op), 0))
        }
        @Expect(strategies.size, 3)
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
        block.AppendExpression(f.b.CreateStore(f.Number(block, -67), global, block))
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
        ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
        let row = arena.typeArena.ReadGlobal(globalId)
        @Expect(row.initializerKind, 1u8)
        @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(-67i64))
        @Expect(arena.HasBody(id), false)
        let body = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func constEvalScalarTryApplyRewritesToGotoNormalSuccessor(): Unit {
        let f = Phase5BFixture()
        let (fn, block, global) = ScalarConstInitializer(f, "answer")
        block.AppendExpression(f.b.CreateStore(f.Number(block, 67), global, block))
        f.Exit(block)

        let (packageInit, entry) = f.Define("packageInit")
        f.pkg.SetPackageInitFunc(packageInit)
        let group = packageInit.GetBody().getOrThrow()
        let normal = f.b.CreateBlock(group)
        let exception = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), fn, FuncCallContext(), normal, exception, entry))
        f.Exit(normal)
        f.Exit(exception)

        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let body = Phase5BBody(pkg, packageInit)
        let entryId = Phase5BEntry(body)
        let before = body.ReadBlock(entryId).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(before).kind), ExprKind.TRY_APPLY)
        let first = body.FirstSuccessor(before)
        let normalId = body.ReadValue(body.Operand(before, first)).meta
        let exceptionId = body.ReadValue(body.Operand(before, first + 1)).meta
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())

        let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(global))
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
        @Expect(!pkg.HasBody(pkg.typeArena.PreparedFunction(fn)))
        ChirArenaVerifier.Verify(body)
        let after = body.ReadBlock(entryId).lastExpr
        @Assert(after != ARENA_INVALID_ID)
        @Assert(ArenaExprKind(body.ReadExpr(after).kind), ExprKind.GOTO)
        @Expect(body.ReadValue(body.Operand(after, body.FirstSuccessor(after))).meta, normalId)
        @Expect(body.ReadBlock(normalId).predLen, 1u32)
        @Expect(body.Predecessor(normalId, 0), entryId)
        @Expect(body.ReadBlock(exceptionId).predLen, 0u32)
    }

    @TestCase
    public func wave5dScalarRewritePreservesSpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.SPAWN)
    }

    @TestCase
    public func wave5dScalarRewritePreservesTrySpawnPayload(): Unit {
        CheckScalarRewrite(ExprKind.TRY_SPAWN)
    }

    @TestCase
    public func wave5dScalarRewritePreservesWrappedRawMethod(): Unit {
        CheckScalarRewrite(ExprKind.APPLY)
    }

    private func CheckScalarRewrite(kind: ExprKind): Unit {
        let f = Phase5BFixture()
        let (referenced, entry, global) = ScalarConstInitializer(f, "referenced")
        entry.AppendExpression(f.b.CreateStore(f.Number(entry, 41), global, entry))
        f.Exit(entry)
        let (dead, deadEntry, deadGlobal) = ScalarConstInitializer(f, "unreferenced")
        deadEntry.AppendExpression(f.b.CreateStore(f.Number(deadEntry, 42), deadGlobal, deadEntry))
        f.Exit(deadEntry)
        let (host, block) = f.Define("loadScalars")
        block.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), dead, FuncCallContext(), block))
        block.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), referenced, FuncCallContext(), block))
        if (kind == ExprKind.APPLY) {
            // A direct callee occurrence alone is removable. A second reference in
            // its annotation requires the declaration to remain addressable.
            let call = f.b.CreateApply(f.c.GetUnitTy(), referenced, FuncCallContext(), block)
            call.Set<WrappedRawMethod, Option<Function>>(Some(referenced))
            block.AppendExpression(call)
            f.Exit(block)
        } else {
            let value = f.Number(block, 0)
            if (kind == ExprKind.SPAWN) {
                let spawnExpr = f.b.CreateSpawn(f.c.GetUnitTy(), value, block)
                spawnExpr.SetExecuteClosure(referenced)
                block.AppendExpression(spawnExpr)
                f.Exit(block)
            } else {
                let group = host.GetBody().getOrThrow()
                let normal = f.b.CreateBlock(group)
                let failure = f.b.CreateBlock(group)
                let spawnExpr = f.b.CreateTrySpawn(f.c.GetUnitTy(), value, normal, failure, block)
                spawnExpr.SetExecuteClosure(referenced)
                block.AppendExpression(spawnExpr)
                f.Exit(normal)
                f.Exit(failure)
            }
        }
        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let types = pkg.typeArena
        let target = types.PreparedFunction(referenced)
        let unreferenced = types.PreparedFunction(dead)
        let initialRebuilds = pkg.globalUsesRebuildCount
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>(), initFuncs: Some([target, unreferenced]), jobs: 8)
        @Assert(types.ReadGlobal(types.PreparedGlobal(global)).initializerKind, 1u8)
        @Expect(types.ReadGlobal(types.PreparedGlobal(deadGlobal)).initializerKind, 1u8)
        @Expect(pkg.globalUsesRebuildCount, initialRebuilds)
        @Expect(!pkg.HasBody(unreferenced))
        @Assert(pkg.HasBody(target))
        let body = Phase5BBody(pkg, host).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body))[0], ExprKindIndex(ExprKind.APPLY))
        @Expect(!pkg.funcUses.contains(unreferenced))
        @Expect(pkg.funcUses[target].size, if (kind == ExprKind.APPLY) { 3 } else { 2 })
    }

    private func ScalarConstInitializer(f: Phase5BFixture, name: String): (Function, Block, GlobalVar) {
        let (fn, entry) = f.Define(name + "Init")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.CONST)
        let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), name)
        global.EnableAttr(Attribute.CONST)
        global.SetInitFunc(fn)
        return (fn, entry, global)
    }

    @TestCase
    public func constEvalWireRoundTripPreservesNonNullConstValueAndSkipsUnrunInitializer(): Unit {
        let f = Phase5BFixture()
        let def = f.b.CreateClassDef(f.pkg.GetName(), "_ConstCell")
        f.pkg.AddClass(def)
        let cell = f.c.GetClassTy(def, ArrayList<Type>())
        let ref = f.c.GetRefTy(cell)
        def.SetType(cell)
        def.AddInstanceVar(MemberVarInfo("value", f.c.GetInt64Ty()))
        for ((name, number) in [("runInit", 67i64), ("unrunInit", 85i64)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.CreateGlobalVar(f.c.GetRefTy(ref), name + "Value")
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(fn)
            let value = f.b.CreateAllocate(ref, cell, entry)
            entry.AppendExpression(value)
            let object = value.GetResult().getOrThrow()
            entry.AppendExpression(f.b.CreateStoreElementRef(f.Number(entry, number), object,
                ArrayList<UInt64>([0]), entry))
            entry.AppendExpression(f.b.CreateStore(object, global, entry))
            f.Exit(entry)
        }
        let wire = f.Import().ToWirePackage()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (explicitOrder in [false, true]) {
            let decoded = Phase5BRoundTrip(wire)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let run = Phase5BFunctionNamed(decoded, "runInit")
            let unrun = Phase5BFunctionNamed(decoded, "unrunInit")
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            if (explicitOrder) { pkg.initFuncsForConstVar.add(run.FunctionId()) }
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            let rewritten = pkg.GetBody(run.FunctionId()).getOrThrow()
            @Expect(!refEq(rewritten, run))
            let body = rewritten.Freeze(verify: true)
            let allocate = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let number = body.ReadLink(allocate).next
            let fieldStore = body.ReadLink(number).next
            let globalStore = body.ReadLink(fieldStore).next
            @Assert(ArenaExprKind(body.ReadExpr(allocate).kind), ExprKind.ALLOCATE)
            @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
            @Expect(body.Operand(globalStore, 0), body.ReadExpr(allocate).result)
            @Expect(refEq(pkg.GetBody(unrun.FunctionId()).getOrThrow(), unrun), explicitOrder)
        }
    }

    private func ConstEvalDependencyFixture(call!: String = "", producerDispatch!: Bool = false):
        (Phase5BFixture, Function, Function) {
        let f = Phase5BFixture()
        let def = f.b.CreateClassDef(f.pkg.GetName(), "_ConstDependency")
        f.pkg.AddClass(def)
        let cell = f.c.GetClassTy(def, ArrayList<Type>())
        let ref = f.c.GetRefTy(cell)
        def.SetType(cell)
        def.AddInstanceVar(MemberVarInfo("value", f.c.GetInt64Ty()))
        let a = f.b.CreateGlobalVar(f.c.GetRefTy(ref), "A")
        let b = f.b.CreateGlobalVar(f.c.GetRefTy(ref), "B")
        let (initA, entryA) = f.Define("initA")
        let (initB, entryB) = f.Define("initB")
        for ((global, fn) in [(a, initA), (b, initB)]) {
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(fn)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
        }
        if (producerDispatch || call == "invoke" || call == "tryInvoke") {
            let (method, methodEntry) = f.Define("readVirtual", parameters: [ref])
            method.EnableAttr(Attribute.VIRTUAL)
            method.EnableAttr(Attribute.CONST)
            def.AddMethod(method)
            f.Exit(methodEntry)
            let (helper, entry) = f.Define("dispatchB")
            helper.EnableAttr(Attribute.CONST)
            let receiver = f.b.CreateAllocate(ref, cell, entry)
            entry.AppendExpression(receiver)
            let context = InvokeCallContext(method, receiver.GetResult().getOrThrow(), FuncCallContext(thisType: Some(ref)))
            if (call == "tryInvoke") {
                let group = helper.GetBody().getOrThrow()
                let success = f.b.CreateBlock(group)
                let failure = f.b.CreateBlock(group)
                entry.AppendExpression(f.b.CreateTryInvoke(f.c.GetUnitTy(), context, success, failure, entry))
                f.Exit(success)
                f.Exit(failure)
            } else {
                entry.AppendExpression(f.b.CreateInvoke(f.c.GetUnitTy(), context, entry))
                f.Exit(entry)
            }
            let caller = if (producerDispatch) { entryB } else { entryA }
            caller.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), helper, FuncCallContext(), caller))
        }
        if (call == "functionArg") {
            let signature = f.c.GetFuncTy(ArrayList<Type>(), ref)
            let external = f.b.CreateFunction(signature, "externalReadB")
            let (helper, entry) = f.Define("acceptFunction", parameters: [signature])
            helper.EnableAttr(Attribute.CONST)
            f.Exit(entry)
            let ctx = FuncCallContext(args: ArrayList<Value>([external]))
            entryA.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), helper, ctx, entryA))
        }
        let read: Expression = if (call == "helper" || call == "callback") {
            let (helper, entry) = f.Define("readB", result: Some(ref))
            helper.EnableAttr(Attribute.CONST)
            let slot = f.b.CreateAllocate(f.c.GetRefTy(ref), ref, entry)
            entry.AppendExpression(slot)
            let result = slot.GetResult().getOrThrow()
            helper.SetReturnValue(result)
            let load = f.b.CreateLoad(ref, b, entry)
            entry.AppendExpression(load)
            entry.AppendExpression(f.b.CreateStore(load.GetResult().getOrThrow(), result, entry))
            f.Exit(entry)
            if (call == "callback") {
                let callback = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>([helper.GetType().getOrThrow()]), ref),
                    "callNow")
                callback.EnableAttr(Attribute.IMPORTED)
                f.b.CreateApply(ref, callback, FuncCallContext(args: ArrayList<Value>([helper])), entryA)
            } else {
                f.b.CreateApply(ref, helper, FuncCallContext(), entryA)
            }
        } else if (call == "unknown") {
            let external = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), ref), "externalReadB")
            f.b.CreateApply(ref, external, FuncCallContext(), entryA)
        } else {
            f.b.CreateLoad(ref, b, entryA)
        }
        entryA.AppendExpression(read)
        entryA.AppendExpression(f.b.CreateStore(read.GetResult().getOrThrow(), a, entryA))
        f.Exit(entryA)
        let allocate = f.b.CreateAllocate(ref, cell, entryB)
        entryB.AppendExpression(allocate)
        let object = allocate.GetResult().getOrThrow()
        entryB.AppendExpression(f.b.CreateStoreElementRef(f.Number(entryB, 67), object, ArrayList<UInt64>([0]), entryB))
        entryB.AppendExpression(f.b.CreateStore(object, b, entryB))
        f.Exit(entryB)
        return (f, initA, initB)
    }

    private func ExpectConstDependency(pkg: ChirArenaPackage, id: FuncId): Unit {
        let body = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
        let alloc = body.ReadBlock(Phase5BEntry(body)).firstExpr
        @Assert(ArenaExprKind(body.ReadExpr(alloc).kind), ExprKind.ALLOCATE)
        let number = body.ReadLink(alloc).next
        let fieldStore = body.ReadLink(number).next
        let store = body.ReadLink(fieldStore).next
        @Expect(ArenaConstOf(body, body.Operand(fieldStore, 0)).getOrThrow().bits, 67u64)
        @Expect(body.Operand(store, 0), body.ReadExpr(alloc).result)
    }

    @TestCase
    public func constEvalWireOrderFollowsPackageInitDependencyWhenDirectoryReversed(): Unit {
        let (f, initA, initB) = ConstEvalDependencyFixture()
        let (fileInit, fileEntry) = f.Define("fileInit")
        fileInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fileInit.EnableAttr(Attribute.INITIALIZER)
        fileEntry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), fileEntry))
        f.Exit(fileEntry)
        let (packageInit, entry) = f.Define("packageInit")
        for (callee in [fileInit, initA]) {
            entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), callee, FuncCallContext(), entry))
        }
        f.Exit(entry)
        f.pkg.SetPackageInitFunc(packageInit)
        let wire = f.Import().ToWirePackage()
        let initless = ChirArenaWirePackage(wire.name, wire.types, wire.functions, globals: wire.globals,
            definitions: wire.definitions, initFunc: ARENA_INVALID_ID)
        for (input in [wire, initless]) {
            let decoded = Phase5BRoundTrip(input)
            let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
            let types = pkg.typeArena
            @Assert(pkg.initFuncsForConstVar.isEmpty())
            @Assert(decoded.globals.map({ id => ArenaSymbolName(types, types.ReadGlobal(id).name) }), ["A", "B"])
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
            ExpectConstDependency(pkg, Phase5BFunctionNamed(decoded, "initA").FunctionId())
        }
    }

    @TestCase
    public func constEvalDirectImportAndNonLinearCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (nonLinear in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.pkg.SetPackageInitFunc(packageInit)
            if (nonLinear) {
                let group = entry.GetParentBlockGroup().getOrThrow()
                let callA = f.b.CreateBlock(group)
                let callB = f.b.CreateBlock(group)
                entry.AppendExpression(f.b.CreateGoTo(callB, entry))
                callB.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), callB))
                callB.AppendExpression(f.b.CreateGoTo(callA, callB))
                callA.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initA, FuncCallContext(), callA))
                f.Exit(callA)
                let wire = Phase5BRoundTrip(ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(f.pkg)))
                let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
                @Assert(pkg.initFuncsForConstVar.isEmpty())
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, Phase5BFunctionNamed(wire, "initA").FunctionId())
            } else {
                for (fn in [initB, initA]) {
                    entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), entry))
                }
                f.Exit(entry)
                let pkg = BuildArenaPhase5BPackage(f.pkg)
                let idA = pkg.typeArena.PreparedFunction(initA)
                let idB = pkg.typeArena.PreparedFunction(initB)
                @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
                pass.RunOnPackage(pkg, ArrayList<BCHIR>())
                ExpectConstDependency(pkg, idA)
            }
        }
        for (call in ["helper", "unknown"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let idA = pkg.typeArena.PreparedFunction(initA)
            let idB = pkg.typeArena.PreparedFunction(initB)
            let original = Phase5BBody(pkg, initA)
            let originalB = Phase5BBody(pkg, initB)
            @Assert(pkg.initFunc, ARENA_INVALID_ID)
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, idB])
            pass.RunOnPackage(pkg, ArrayList<BCHIR>())
            if (call == "helper") {
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(refEq(Phase5BBody(pkg, initA), original))
                @Expect(!refEq(Phase5BBody(pkg, initB), originalB))
            }
        }
    }

    @TestCase
    public func constEvalTryApplyAndDiamondCfgPackageInitPreserveDependencyOrder(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["tryApply", "diamond", "empty"]) {
            let (f, initA, initB) = ConstEvalDependencyFixture()
            let (packageInit, entry) = f.Define("packageInit")
            f.pkg.SetPackageInitFunc(packageInit)
            let group = packageInit.GetBody().getOrThrow()
            if (shape == "tryApply") {
                let callA = f.b.CreateBlock(group)
                let success = f.b.CreateBlock(group)
                let failure = f.b.CreateBlock(group)
                entry.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), initB, FuncCallContext(), callA, failure, entry))
                callA.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), initA, FuncCallContext(), success, failure, callA))
                f.Exit(success)
                f.Exit(failure)
            } else if (shape == "diamond") {
                let join = f.b.CreateBlock(group)
                let callB = f.b.CreateBlock(group)
                let condition = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(false), entry)
                entry.AppendExpression(condition)
                entry.AppendExpression(f.b.CreateBranch(condition.GetResult().getOrThrow(), join, callB, entry))
                callB.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), callB))
                callB.AppendExpression(f.b.CreateGoTo(join, callB))
                join.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initA, FuncCallContext(), join))
                f.Exit(join)
            } else {
                f.Exit(entry)
            }
            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let idA = pkg.typeArena.PreparedFunction(initA)
            @Assert(pkg.initFuncsForConstVar.toArray(), [idA, pkg.typeArena.PreparedFunction(initB)])
            // A fallback seeded only with B cannot mask a missed TRY_APPLY to A.
            if (shape == "tryApply") { pkg.initFuncsForConstVar.remove(at: 0) }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            ExpectConstDependency(pkg, idA)
            @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB", "initA"])
        }
    }

    @TestCase
    public func constEvalUniformUnresolvedAndInvokeFilteringPreservesIndependentInit(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (call in ["unknown", "invoke", "tryInvoke"]) {
            for (mode in ["packageInit", "explicit", "fallback"]) {
                let (f, initA, initB) = ConstEvalDependencyFixture(call: call)
                if (mode == "packageInit") {
                    let (packageInit, entry) = f.Define("packageInit")
                    for (fn in [initB, initA]) {
                        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), entry))
                    }
                    f.Exit(entry)
                    f.pkg.SetPackageInitFunc(packageInit)
                }
                let pkg = BuildArenaPhase5BPackage(f.pkg)
                let originalA = Phase5BBody(pkg, initA)
                let originalB = Phase5BBody(pkg, initB)
                let idB = originalB.FunctionId()
                let dependencies = ArrayList<BCHIR>()
                let explicit: Option<Array<FuncId>> = if (mode == "explicit") { Some([idB]) } else { None }
                pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
                @Expect(refEq(Phase5BBody(pkg, initA), originalA))
                @Expect(!refEq(Phase5BBody(pkg, initB), originalB))
                @Expect(dependencies[0].initFuncsForConsts.toArray(), ["initB"])
                @Expect(!dependencies[0].GetFunctions().any({ entry => entry.name == "initA" || entry.name == "dispatchB" }))
                ExpectConstDependency(pkg, idB)
            }
        }
    }

    @TestCase
    public func constEvalDiamondBranchTrueSkipsUntakenInitializer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (shape in ["true", "runtimeBranch", "runtimeSwitch", "conditionalOnly"]) {
            let f = Phase5BFixture()
            let (initA, entryA, a) = ScalarConstInitializer(f, "a")
            let (initB, entryB, b) = ScalarConstInitializer(f, "b")
            entryA.AppendExpression(f.b.CreateStore(f.Number(entryA, 67), a, entryA))
            entryB.AppendExpression(f.b.CreateStore(f.Number(entryB, 85), b, entryB))
            f.Exit(entryA)
            f.Exit(entryB)
            let conditionType = if (shape == "runtimeSwitch") { f.c.GetInt64Ty() } else { f.c.GetBoolTy() }
            let (packageInit, entry) = f.Define("packageInit", parameters: [conditionType])
            f.pkg.SetPackageInitFunc(packageInit)
            let group = packageInit.GetBody().getOrThrow()
            let join = f.b.CreateBlock(group)
            let callB = f.b.CreateBlock(group)
            let condition: Value = if (shape == "true") {
                let literal = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(true), entry)
                entry.AppendExpression(literal)
                literal.GetResult().getOrThrow()
            } else {
                packageInit.GetParam(0)
            }
            if (shape == "runtimeSwitch") {
                entry.AppendExpression(f.b.CreateMultiBranch(condition, join, ArrayList<UInt64>([1]),
                    ArrayList<Block>([callB]), entry))
            } else {
                entry.AppendExpression(f.b.CreateBranch(condition, join, callB, entry))
            }
            callB.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), callB))
            callB.AppendExpression(f.b.CreateGoTo(join, callB))
            if (shape != "conditionalOnly") {
                join.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initA, FuncCallContext(), join))
            }
            f.Exit(join)

            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let originalB = Phase5BBody(pkg, initB)
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies)
            let expectA = shape != "conditionalOnly"
            @Expect(dependencies[0].initFuncsForConsts.toArray(), if (expectA) { ["aInit"] } else { [] })
            @Expect(pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(a)).initializerKind,
                if (expectA) { 1u8 } else { 2u8 })
            @Expect(pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(b)).initializerKind, 2u8)
            @Expect(refEq(Phase5BBody(pkg, initB), originalB))
        }
    }

    @TestCase
    public func constEvalExcludesDependentConsumersFunctionArgOperandsAndAllowsDependencyImports(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (mode in ["packageInit", "explicit", "fallback", "lateProducer", "unscheduledProducer", "functionArg"]) {
            let blockedProducer = mode == "packageInit" || mode == "explicit" || mode == "fallback"
            let call = if (mode == "functionArg") { "functionArg" } else { "helper" }
            let (f, initA, initB) = ConstEvalDependencyFixture(call: call, producerDispatch: blockedProducer)
            let (initC, entryC, c) = ScalarConstInitializer(f, "c")
            entryC.AppendExpression(f.b.CreateStore(f.Number(entryC, 23), c, entryC))
            f.Exit(entryC)
            if (mode == "packageInit" || mode == "unscheduledProducer") {
                let parameters: Array<Type> = if (mode == "packageInit") { [] } else { [f.c.GetBoolTy()] }
                let (packageInit, entry) = f.Define("packageInit", parameters: parameters)
                f.pkg.SetPackageInitFunc(packageInit)
                var join = entry
                if (mode == "packageInit") {
                    entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), entry))
                } else {
                    let group = packageInit.GetBody().getOrThrow()
                    join = f.b.CreateBlock(group)
                    let callB = f.b.CreateBlock(group)
                    entry.AppendExpression(f.b.CreateBranch(packageInit.GetParam(0), join, callB, entry))
                    callB.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initB, FuncCallContext(), callB))
                    callB.AppendExpression(f.b.CreateGoTo(join, callB))
                }
                for (fn in [initA, initC]) {
                    join.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), join))
                }
                f.Exit(join)
            }

            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let originalA = Phase5BBody(pkg, initA)
            let originalB = Phase5BBody(pkg, initB)
            let idA = originalA.FunctionId()
            let idB = originalB.FunctionId()
            let idC = pkg.typeArena.PreparedFunction(initC)
            let explicit: Option<Array<FuncId>> = match (mode) {
                case "explicit" => Some([idB, idA, idC])
                case "lateProducer" => Some([idA, idB, idC])
                case "functionArg" => Some([idB, idC])
                case _ => None
            }
            let dependencies = ArrayList<BCHIR>()
            pass.RunOnPackage(pkg, dependencies, initFuncs: explicit)
            let evaluatesB = !blockedProducer && mode != "unscheduledProducer"
            let bchir = dependencies[0]
            @Expect(bchir.initFuncsForConsts.toArray(), if (evaluatesB) { ["initB", "cInit"] } else { ["cInit"] })
            @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initA" }))
            @Expect(refEq(Phase5BBody(pkg, initA), originalA))
            if (evaluatesB) {
                ExpectConstDependency(pkg, idB)
            } else {
                @Expect(refEq(Phase5BBody(pkg, initB), originalB))
            }
            if (blockedProducer) {
                @Expect(!bchir.GetFunctions().any({ fn => fn.name == "initB" || fn.name == "dispatchB" ||
                    fn.name == "readB" }))
            }
            let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(c))
            @Assert(row.initializerKind, 1u8)
            @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
        }

        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()
        let (initializer, entry, global) = ScalarConstInitializer(f, "imported")
        let imported = f.b.CreateFunction(f.c.GetFuncTy(ArrayList<Type>(), int), "readDependency")
        imported.EnableAttr(Attribute.IMPORTED)
        let call = f.b.CreateApply(int, imported, FuncCallContext(), entry)
        entry.AppendExpression(call)
        entry.AppendExpression(f.b.CreateStore(call.GetResult().getOrThrow(), global, entry))
        f.Exit(entry)
        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.INT64)
        bytecode.Push8Bytes(67)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("readDependency", bytecode)
        let dependencies = ArrayList<BCHIR>([dependency])
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["importedInit"])
        @Expect(!pkg.HasBody(pkg.typeArena.PreparedFunction(initializer)))
        let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(global))
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalExcludedTryApplyKeepsExceptionEdgeAndSkipsNormalOnlySuccessor(): Unit {
        let (f, _, initB) = ConstEvalDependencyFixture(producerDispatch: true)
        let (initC, entryC, c) = ScalarConstInitializer(f, "c")
        entryC.AppendExpression(f.b.CreateStore(f.Number(entryC, 23), c, entryC))
        f.Exit(entryC)
        let (packageInit, entry) = f.Define("packageInit")
        f.pkg.SetPackageInitFunc(packageInit)
        let group = packageInit.GetBody().getOrThrow()
        let normal = f.b.CreateBlock(group)
        let exception = f.b.CreateBlock(group)
        entry.AppendExpression(f.b.CreateTryApply(f.c.GetUnitTy(), initB, FuncCallContext(), normal, exception, entry))
        normal.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), initC, FuncCallContext(), normal))
        f.Exit(normal)
        f.Exit(exception)

        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let body = Phase5BBody(pkg, packageInit)
        let originalC = Phase5BBody(pkg, initC)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.isEmpty())
        @Assert(pkg.HasBody(originalC.FunctionId()))
        @Expect(refEq(Phase5BBody(pkg, initC), originalC))
        @Expect(pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(c)).initializerKind, 2u8)
        let term = body.ReadBlock(Phase5BEntry(body)).lastExpr
        @Assert(ArenaExprKind(body.ReadExpr(term).kind), ExprKind.TRY_APPLY)
        let exc = body.ReadValue(body.Operand(term, body.FirstSuccessor(term) + 1)).meta
        @Expect(body.ReadBlock(exc).predLen, 1u32)
        ChirArenaVerifier.Verify(body)
    }

    @TestCase
    public func constEvalCrossPackagePlaceholderGlobalExcludesConsumer(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = Phase5BFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let ref = p.c.GetRefTy(int)
        let b = p.b.CreateGlobalVar(p.c.GetRefTy(ref), "B", packageName: p.pkg.GetName())
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        b.EnableAttr(Attribute.CONST)
        b.SetInitFunc(initB)
        let external = p.b.CreateFunction(p.c.GetFuncTy(ArrayList<Type>(), ref), "unresolvedProducer")
        let create = p.b.CreateApply(ref, external, FuncCallContext(), entryB)
        entryB.AppendExpression(create)
        entryB.AppendExpression(p.b.CreateStore(create.GetResult().getOrThrow(), b, entryB))
        p.Exit(entryB)
        let literal = p.b.CreateGlobalVar(ref, "literal", packageName: p.pkg.GetName())
        literal.EnableAttr(Attribute.CONST)
        literal.SetInitializer(p.b.CreateLiteralValue(IntLiteral(67), int))
        pass.RunOnPackage(BuildArenaPhase5BPackage(p.pkg), dependencies)
        @Expect(dependencies[0].GetGlobalVars().any({ entry => entry.name == "B" &&
            entry.definition.Get(0) == OpCodeIndex(OpCode.NULLPTR) &&
            entry.definition.GetMangledNameAnnotation(0) == "initB" }))

        let q = Phase5BFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qRef = q.c.GetRefTy(qInt)
        let (initA, entryA) = q.Define("initA")
        initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initA.EnableAttr(Attribute.CONST)
        let a = q.b.CreateGlobalVar(q.c.GetRefTy(qRef), "A")
        a.EnableAttr(Attribute.CONST)
        a.SetInitFunc(initA)
        let (initC, entryC, c) = ScalarConstInitializer(q, "c")
        for ((name, ty, entry, target) in [("B", qRef, entryA, a), ("literal", qInt, entryC, c)]) {
            let imported = q.b.CreateGlobalVar(q.c.GetRefTy(ty), name, packageName: p.pkg.GetName())
            imported.EnableAttr(Attribute.IMPORTED)
            imported.EnableAttr(Attribute.CONST)
            let load = q.b.CreateLoad(ty, imported, entry)
            entry.AppendExpression(load)
            entry.AppendExpression(q.b.CreateStore(load.GetResult().getOrThrow(), target, entry))
            q.Exit(entry)
        }
        let pkg = BuildArenaPhase5BPackage(q.pkg)
        let originalA = Phase5BBody(pkg, initA)
        pass.RunOnPackage(pkg, dependencies)
        @Expect(dependencies[1].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(Phase5BBody(pkg, initA), originalA))
        @Expect(pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(a)).initializerKind, 2u8)
        @Expect(!pkg.HasBody(pkg.typeArena.PreparedFunction(initC)))
        let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(c))
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 67u64)
    }

    @TestCase
    public func constEvalCrossPackageDepFuncPlaceholderExcludedAndEvaluatedScalarPropagates(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let dependencies = ArrayList<BCHIR>()
        let p = Phase5BFixture(packageName: "producer")
        let int = p.c.GetInt64Ty()
        let def = p.b.CreateClassDef(p.pkg.GetName(), "_CrossPackageCell")
        p.pkg.AddClass(def)
        let cell = p.c.GetClassTy(def, ArrayList<Type>())
        def.SetType(cell)
        def.AddInstanceVar(MemberVarInfo("value", int))
        let ref = p.c.GetRefTy(cell)
        let b = p.b.CreateGlobalVar(p.c.GetRefTy(ref), "B", packageName: p.pkg.GetName())
        let (initB, entryB) = p.Define("initB")
        initB.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initB.EnableAttr(Attribute.CONST)
        b.EnableAttr(Attribute.CONST)
        b.SetInitFunc(initB)
        let allocate = p.b.CreateAllocate(ref, cell, entryB)
        entryB.AppendExpression(allocate)
        let object = allocate.GetResult().getOrThrow()
        entryB.AppendExpression(p.b.CreateStoreElementRef(p.Number(entryB, 67), object, ArrayList<UInt64>([0]), entryB))
        entryB.AppendExpression(p.b.CreateStore(object, b, entryB))
        p.Exit(entryB)

        let (_, entryS, s) = ScalarConstInitializer(p, "S")
        let sum = p.b.CreateBinaryExpression(ExprKind.ADD, int, p.Number(entryS, 40), p.Number(entryS, 27), entryS)
        entryS.AppendExpression(sum)
        entryS.AppendExpression(p.b.CreateStore(sum.GetResult().getOrThrow(), s, entryS))
        p.Exit(entryS)
        let (readB, bodyB) = p.Define("readB", result: Some(ref))
        let (readS, bodyS) = p.Define("readS", result: Some(int))
        let (readBAgain, bodyBAgain) = p.Define("readBAgain", result: Some(ref))
        let loadB = p.b.CreateLoad(ref, b, bodyB)
        let loadS = p.b.CreateLoad(int, s, bodyS)
        let callB = p.b.CreateApply(ref, readB, FuncCallContext(), bodyBAgain)
        for ((fn, entry, ty, read) in [(readB, bodyB, ref, loadB as Expression),
            (readS, bodyS, int, loadS as Expression), (readBAgain, bodyBAgain, ref, callB as Expression)]) {
            fn.EnableAttr(Attribute.CONST)
            fn.EnableAttr(Attribute.PUBLIC)
            let slot = p.b.CreateAllocate(p.c.GetRefTy(ty), ty, entry)
            entry.AppendExpression(slot)
            let ret = slot.GetResult().getOrThrow()
            fn.SetReturnValue(ret)
            let value = read.getOrThrow()
            entry.AppendExpression(value)
            entry.AppendExpression(p.b.CreateStore(value.GetResult().getOrThrow(), ret, entry))
            p.Exit(entry)
        }
        let producer = BuildArenaPhase5BPackage(p.pkg)
        let originalB = Phase5BBody(producer, initB)
        pass.RunOnPackage(producer, dependencies)
        @Expect(!refEq(Phase5BBody(producer, initB), originalB))
        ExpectConstDependency(producer, producer.typeArena.PreparedFunction(initB))

        let q = Phase5BFixture(packageName: "consumer")
        let qInt = q.c.GetInt64Ty()
        let qDef = q.b.CreateClassDef(p.pkg.GetName(), "_CrossPackageCell")
        qDef.EnableAttr(Attribute.IMPORTED)
        let qCell = q.c.GetClassTy(qDef, ArrayList<Type>())
        qDef.SetType(qCell)
        let qRef = q.c.GetRefTy(qCell)
        let (initA, entryA) = q.Define("initA")
        let (initIndirect, entryIndirect) = q.Define("initIndirect")
        let a = q.b.CreateGlobalVar(q.c.GetRefTy(qRef), "A")
        let indirect = q.b.CreateGlobalVar(q.c.GetRefTy(qRef), "Indirect")
        for ((fn, entry, target, name) in [(initA, entryA, a, "readB"),
            (initIndirect, entryIndirect, indirect, "readBAgain")]) {
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            target.EnableAttr(Attribute.CONST)
            target.SetInitFunc(fn)
            let reader = q.b.CreateFunction(q.c.GetFuncTy(ArrayList<Type>(), qRef), name, packageName: p.pkg.GetName())
            reader.EnableAttr(Attribute.IMPORTED)
            reader.EnableAttr(Attribute.CONST)
            let call = q.b.CreateApply(qRef, reader, FuncCallContext(), entry)
            entry.AppendExpression(call)
            entry.AppendExpression(q.b.CreateStore(call.GetResult().getOrThrow(), target, entry))
            q.Exit(entry)
        }
        let (initDirectS, entryDirectS, directS) = ScalarConstInitializer(q, "DirectS")
        let (initCallS, entryCallS, callS) = ScalarConstInitializer(q, "CallS")
        let importedS = q.b.CreateGlobalVar(q.c.GetRefTy(qInt), "S", packageName: p.pkg.GetName())
        importedS.EnableAttr(Attribute.IMPORTED)
        importedS.EnableAttr(Attribute.CONST)
        let importedReadS = q.b.CreateFunction(q.c.GetFuncTy(ArrayList<Type>(), qInt), "readS", packageName: p.pkg.GetName())
        importedReadS.EnableAttr(Attribute.IMPORTED)
        importedReadS.EnableAttr(Attribute.CONST)
        let load = q.b.CreateLoad(qInt, importedS, entryDirectS)
        entryDirectS.AppendExpression(load)
        entryDirectS.AppendExpression(q.b.CreateStore(load.GetResult().getOrThrow(), directS, entryDirectS))
        q.Exit(entryDirectS)
        let call = q.b.CreateApply(qInt, importedReadS, FuncCallContext(), entryCallS)
        entryCallS.AppendExpression(call)
        entryCallS.AppendExpression(q.b.CreateStore(call.GetResult().getOrThrow(), callS, entryCallS))
        q.Exit(entryCallS)
        let consumer = BuildArenaPhase5BPackage(q.pkg)
        let originalA = Phase5BBody(consumer, initA)
        let originalIndirect = Phase5BBody(consumer, initIndirect)
        pass.RunOnPackage(consumer, dependencies)
        @Expect(refEq(Phase5BBody(consumer, initA), originalA))
        @Expect(refEq(Phase5BBody(consumer, initIndirect), originalIndirect))
        for (target in [a, indirect]) {
            @Expect(consumer.typeArena.ReadGlobal(consumer.typeArena.PreparedGlobal(target)).initializerKind, 2u8)
        }
        for ((fn, target) in [(initDirectS, directS), (initCallS, callS)]) {
            @Expect(!consumer.HasBody(consumer.typeArena.PreparedFunction(fn)))
            let row = consumer.typeArena.ReadGlobal(consumer.typeArena.PreparedGlobal(target))
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalCrossPackageDepFuncWithInvokeExcludedWhileSafeScalarFolds(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let className = "_CrossPackageDispatchCell"
        let dependency = BCHIR()
        dependency.packageName = "producer"
        let cellInfo = BCHIRSClassInfo()
        cellInfo.finalizerKnown = true
        cellInfo.vtable["get"] = "getImpl"
        dependency.AddSClass(className, cellInfo)
        let placeholder = BCHIRDefinition()
        BCHIRPushOpWithName(placeholder, OpCode.NULLPTR, "initB")
        dependency.AddGlobalVar("B", placeholder)
        let scalar = BCHIRDefinition()
        scalar.PushOp(OpCode.INT64)
        scalar.Push8Bytes(67)
        dependency.AddGlobalVar("S", scalar)
        for ((name, global) in [("getImpl", "B"), ("readS", "S")]) {
            let reader = BCHIRDefinition()
            reader.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(reader, OpCode.GVAR, global)
            reader.PushCell(0)
            reader.PushOp(OpCode.DEREF)
            reader.PushOp(OpCode.RETURN)
            dependency.AddFunction(name, reader)
        }

        for (op in [OpCode.INVOKE, OpCode.INVOKE_EXC]) {
            let dispatch = BCHIRDefinition()
            dispatch.PushOp(OpCode.DROP)
            BCHIRPushOpWithName(dispatch, OpCode.ALLOCATE_CLASS, className)
            dispatch.PushCell(0)
            dispatch.PushCell(0)
            BCHIRPushOpWithName(dispatch, op, "get")
            dispatch.PushCell(1)
            dispatch.PushCell(0)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushCell(dispatch.NextIndex() + 2) }
            dispatch.PushOp(OpCode.RETURN)
            if (op == OpCode.INVOKE_EXC) { dispatch.PushOp(OpCode.ABORT) }
            dependency.AddFunction("dispatch", dispatch)

            let q = Phase5BFixture(packageName: "consumer")
            let def = q.b.CreateClassDef(dependency.packageName, className)
            def.EnableAttr(Attribute.IMPORTED)
            let cell = q.c.GetClassTy(def, ArrayList<Type>())
            def.SetType(cell)
            let ref = q.c.GetRefTy(cell)
            let (initA, entryA) = q.Define("initA")
            initA.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            initA.EnableAttr(Attribute.CONST)
            let a = q.b.CreateGlobalVar(q.c.GetRefTy(ref), "A")
            a.EnableAttr(Attribute.CONST)
            a.SetInitFunc(initA)
            let (initS, entryS, s) = ScalarConstInitializer(q, "resultS")
            for ((name, ty, entry, target) in [("dispatch", ref, entryA, a),
                ("readS", q.c.GetInt64Ty(), entryS, s)]) {
                let reader = q.b.CreateFunction(q.c.GetFuncTy(ArrayList<Type>(), ty), name,
                    packageName: dependency.packageName)
                reader.EnableAttr(Attribute.IMPORTED)
                reader.EnableAttr(Attribute.CONST)
                let call = q.b.CreateApply(ty, reader, FuncCallContext(), entry)
                entry.AppendExpression(call)
                entry.AppendExpression(q.b.CreateStore(call.GetResult().getOrThrow(), target, entry))
                q.Exit(entry)
            }
            let consumer = BuildArenaPhase5BPackage(q.pkg)
            let originalA = Phase5BBody(consumer, initA)
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(consumer, dependencies)
            @Expect(dependencies[1].initFuncsForConsts.toArray(), ["resultSInit"])
            @Expect(refEq(Phase5BBody(consumer, initA), originalA))
            @Expect(consumer.typeArena.ReadGlobal(consumer.typeArena.PreparedGlobal(a)).initializerKind, 2u8)
            @Expect(!consumer.HasBody(consumer.typeArena.PreparedFunction(initS)))
            let row = consumer.typeArena.ReadGlobal(consumer.typeArena.PreparedGlobal(s))
            @Assert(row.initializerKind, 1u8)
            @Expect(consumer.typeArena.ReadConstant(row.initializer).bits, 67u64)
        }
    }

    @TestCase
    public func constEvalFunctionArgGlobalReadRespectsProducerScheduleOrder(): Unit {
        let dependency = BCHIR()
        dependency.packageName = "dependency"
        let bytecode = BCHIRDefinition()
        bytecode.SetNumArgs(1)
        bytecode.SetNumLVars(1)
        bytecode.PushOp(OpCode.LVAR_SET)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.DROP)
        bytecode.PushOp(OpCode.LVAR)
        bytecode.PushCell(0)
        bytecode.PushOp(OpCode.APPLY)
        bytecode.PushCell(1)
        bytecode.PushOp(OpCode.RETURN)
        dependency.AddFunction("callNow", bytecode)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        for (producerFirst in [false, true]) {
            let (f, initA, initB) = ConstEvalDependencyFixture(call: "callback")
            let pkg = BuildArenaPhase5BPackage(f.pkg)
            let originalA = Phase5BBody(pkg, initA)
            let idA = originalA.FunctionId()
            let idB = pkg.typeArena.PreparedFunction(initB)
            let dependencies = ArrayList<BCHIR>([dependency])
            pass.RunOnPackage(pkg, dependencies, initFuncs: Some(if (producerFirst) { [idB, idA] } else { [idA, idB] }))
            ExpectConstDependency(pkg, idB)
            if (producerFirst) {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB", "initA"])
                ExpectConstDependency(pkg, idA)
            } else {
                @Expect(dependencies[1].initFuncsForConsts.toArray(), ["initB"])
                @Expect(refEq(Phase5BBody(pkg, initA), originalA))
            }
        }
    }

    @TestCase
    public func constEvalNonConstLocalHelperExcludedWithoutAbortingIndependentInit(): Unit {
        let f = Phase5BFixture()
        let (helper, helperEntry) = f.Define("ordinaryHelper")
        f.Exit(helperEntry)
        let (special, specialEntry) = f.Define("_CNat6String7toArrayHv")
        f.Exit(specialEntry)
        let (initA, entryA, a) = ScalarConstInitializer(f, "a")
        let (_, entryC, c) = ScalarConstInitializer(f, "c")
        for ((callee, entry, output) in [(helper, entryA, a), (special, entryC, c)]) {
            entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), callee, FuncCallContext(), entry))
            entry.AppendExpression(f.b.CreateStore(f.Number(entry, 23), output, entry))
            f.Exit(entry)
        }
        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let originalA = Phase5BBody(pkg, initA)
        let dependencies = ArrayList<BCHIR>()
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, dependencies)
        @Expect(dependencies[0].initFuncsForConsts.toArray(), ["cInit"])
        @Expect(refEq(Phase5BBody(pkg, initA), originalA))
        let row = pkg.typeArena.ReadGlobal(pkg.typeArena.PreparedGlobal(c))
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 23u64)
    }

    @TestCase
    public func constEvalDoesNotPublishPartialResultsAfterAnInitializerAborts(): Unit {
        let f = Phase5BFixture()
        let (external, externalEntry) = f.Define("unsupportedConstCall", cfunc: true)
        external.EnableAttr(Attribute.CONST)
        f.Exit(externalEntry)
        for ((name, aborts) in [("completeInit", false), ("abortInit", true)]) {
            let (fn, entry) = f.Define(name)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Value")
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(fn)
            entry.AppendExpression(f.b.CreateStore(f.Number(entry, 67), global, entry))
            if (aborts) { entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), external, FuncCallContext(), entry)) }
            f.Exit(entry)
        }
        let wire = Phase5BRoundTrip(f.Import().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        for (id in pkg.globals) {
            let row = pkg.typeArena.ReadGlobal(id)
            @Expect(row.initializerKind, 2u8)
            let fn = pkg.typeArena.ReadFunction(row.initializer)
            let body = Phase5BFunctionNamed(wire, ArenaSymbolName(pkg.typeArena, fn.name))
            @Expect(refEq(pkg.GetBody(row.initializer).getOrThrow(), body))
        }
    }

    @TestCase
    public func constEvalPreservesOverflowStrategyOnTryDiv(): Unit {
        let cases: Array<(String, OverflowStrategy, Int64, Int64, Option<Int64>)> = [
            ("wrapMinDivNeg1", OverflowStrategy.WRAPPING, Int64.Min, -1, Some(Int64.Min)),
            ("satMinDivNeg1", OverflowStrategy.SATURATING, Int64.Min, -1, Some(Int64.Max)),
            ("throwMinDivNeg1", OverflowStrategy.THROWING, Int64.Min, -1, None),
            ("wrapDivZero", OverflowStrategy.WRAPPING, 1, 0, None)
        ]
        for ((name, strategy, lhsVal, rhsVal, expected) in cases) {
            let f = Phase5BFixture(packageName: "trydiv_" + name)
            let (fn, entry) = f.Define(name + "Init")
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.CONST)
            let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), name + "Value")
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(fn)
            let group = fn.GetBody().getOrThrow()
            let success = f.b.CreateBlock(group)
            let errorBlock = f.b.CreateBlock(group)
            let div = f.b.CreateTryBinaryExpression(f.c.GetInt64Ty(), ExprKind.DIV,
                f.Number(entry, lhsVal), f.Number(entry, rhsVal), success, errorBlock, entry)
            div.SetOverflowStrategy(strategy)
            entry.AppendExpression(div)
            success.AppendExpression(f.b.CreateStore(div.GetResult().getOrThrow(), global, success))
            f.Exit(success)
            f.Exit(errorBlock)
            let (packageInit, pkgEntry) = f.Define("packageInit")
            f.pkg.SetPackageInitFunc(packageInit)
            f.pkg.SetPackageLiteralInitFunc(packageInit)
            pkgEntry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), fn, FuncCallContext(), pkgEntry))
            f.Exit(pkgEntry)

            let arena = f.Import()
            let globalId = arena.typeArena.PreparedGlobal(global)
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(BasicSourceManager())
            ArenaConstEval(diag).RunOnPackage(arena, ArrayList<BCHIR>())
            let row = arena.typeArena.ReadGlobal(globalId)
            match (expected) {
                case Some(want) =>
                    @Expect(diag.GetErrorCount(), 0)
                    @Assert(row.initializerKind, 1u8)
                    @Expect(arena.typeArena.ReadConstant(row.initializer).bits, BCHIRUInt64FromCell(want))
                case None =>
                    @Expect(diag.GetErrorCount() > 0, true)
                    @Expect(row.initializerKind, 2u8)
            }
        }
    }

    @TestCase
    public func importedBodiesDetachAndGlobalUsesAreRebuilt(): Unit {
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
        ArenaReplaceSrcCodeImportedVal().Run(arena)
        let id = arena.typeArena.PreparedFunction(fn)
        @Expect(arena.HasBody(id), false)
        @Expect(arena.typeArena.ReadFunction(id).defined, false)
        @Expect(old.Freeze(verify: true).ExprCount(), count)
        @Expect(arena.funcUses[id].size, 1)
        @Expect(arena.globalUses.contains(arena.typeArena.PreparedGlobal(global)), false)
        let verified = Phase5BBody(arena, user).Freeze(verify: true)
        @Expect(Phase5BKinds(verified, Phase5BEntry(verified)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
    }

    @TestCase
    public func importedCleanupExportsRetainedDeclarationsAndDropsDeadRows(): Unit {
        let f = Phase5BFixture()
        let (keep, keepEntry) = f.Define("retainImportedDeclaration")
        keep.EnableAttr(Attribute.IMPORTED)
        f.Exit(keepEntry)
        let (dead, deadEntry) = f.Define("deadLambda")
        dead.SetFuncKind(FuncKind.LAMBDA)
        f.Exit(deadEntry)
        let (initializer, initEntry) = f.Define("deadInitializer")
        initializer.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        f.Exit(initEntry)
        let global = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetInt64Ty()), "retainImportedGlobal")
        global.SetInitFunc(initializer)
        global.EnableAttr(Attribute.IMPORTED)
        let cls = f.b.CreateClassDef(f.pkg.GetName(), "DeadClass")
        f.pkg.AddClass(cls)
        cls.SetType(f.c.GetClassTy(cls, ArrayList<Type>()))
        let (method, methodEntry) = f.Define("deadMethod")
        cls.AddMethod(method)
        f.Exit(methodEntry)
        let (_, userEntry) = f.Define("keepUser")
        for (callee in [keep, dead, initializer, method]) {
            userEntry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), callee, FuncCallContext(), userEntry))
        }
        f.Exit(userEntry)
        let legacy = f.Import()
        for (pkg in [legacy, ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(legacy.ToWirePackage()))]) {
            let wire = pkg.ToWirePackage()
            let deadId = Phase5BFunctionNamed(wire, "deadLambda").FunctionId()
            ArenaReplaceSrcCodeImportedVal().Run(pkg, uselessClasses: wire.definitions, uselessLambda: [deadId])
            let out = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
            let keepRow = Phase5BFunctionNamed(out, "retainImportedDeclaration")
            @Expect(keepRow.RootGroup(), ARENA_INVALID_ID)
            @Expect(out.functions.size, 2)
            @Expect(out.definitions.isEmpty())
            @Expect(out.types.ReadGlobal(out.globals[0]).initializerKind, 0u8)
            let surviving = Phase5BFunctionNamed(out, "keepUser")
            @Expect(Phase5BKinds(surviving, Phase5BEntry(surviving)),
                [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
            @Expect(pkg.funcUses.contains(deadId), false)
        }
    }

    private func ImportedDefaultHostFixture(): (Phase5BFixture, Function) {
        let f = Phase5BFixture()
        let int = f.c.GetInt64Ty()
        let (host, entry) = f.Define("importedDefaultHost", parameters: [int, int])
        host.EnableAttr(Attribute.IMPORTED)
        f.Exit(entry)
        for (i in 0..2) {
            let (helper, helperEntry) = f.Define("defaultHelper${i}", result: Some(int))
            helper.SetParamDftValHostParam(host.GetParam(i))
            let anno = CustomAnnoInstance("ParamAnno${i}", ArrayList<String>(), DebugLocation())
            host.GetParam(i).SetAnnoInfo(AnnoInfo("none", ArrayList<CustomAnnoInstance>([anno])))
            let allocate = f.b.CreateAllocate(f.c.GetRefTy(int), int, helperEntry)
            helperEntry.AppendExpression(allocate)
            let result = allocate.GetResult().getOrThrow()
            helper.SetReturnValue(result)
            helperEntry.AppendExpression(f.b.CreateStore(f.Number(helperEntry, i), result, helperEntry))
            f.Exit(helperEntry)
        }
        return (f, host)
    }

    private func ExpectDetachedDefaultHostLinks(pkg: ChirArenaPackage): Unit {
        let original = Phase5BFunctionNamed(ArenaPhase5BWirePackage(pkg), "importedDefaultHost")
        @Assert(original.RootGroup() != ARENA_INVALID_ID)
        ArenaReplaceSrcCodeImportedVal().Run(pkg)
        @Expect(pkg.HasBody(original.FunctionId()), false)
        ExpectDefaultHostLinks(Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg)))
    }

    private func ExpectDefaultHostLinks(out: ChirArenaWirePackage): Unit {
        let decl = Phase5BFunctionNamed(out, "importedDefaultHost")
        @Assert(decl.RootGroup(), ARENA_INVALID_ID)
        for (i in 0..2) {
            let helper = Phase5BFunctionNamed(out, "defaultHelper${i}").FunctionId()
            let extra = out.metadata.funcs[helper]
            let param = extra.hostParam
            @Expect(extra.hostFunc, decl.FunctionId())
            @Expect(decl.ReadValue(param).meta, UInt32(i))
            @Expect(decl.ParameterDefault(param), helper)
            let key = (UInt64(decl.FunctionId()) << 32) | UInt64(param)
            let annotations = out.metadata.Anno(out.types, out.metadata.params[key]).GetCustomAnnoInstances()
            @Assert(annotations.size, 1)
            @Expect(annotations[0].GetAnnoClassName(), "ParamAnno${i}")
        }
    }

    @TestCase
    public func cleanupImportedFunctionWithDefaultHelperRemapsHostParamAcrossCR01(): Unit {
        let (f, _) = ImportedDefaultHostFixture()
        let decoded = Phase5BDecode(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
        ExpectDetachedDefaultHostLinks(ChirArenaPackage.BuildFromWirePackage(decoded))
    }

    @TestCase
    public func cleanupDirectImportedFunctionWithDefaultHelperPreservesReverseHostLink(): Unit {
        let (f, _) = ImportedDefaultHostFixture()
        ExpectDetachedDefaultHostLinks(BuildArenaPhase5BPackage(f.pkg))
    }

    @TestCase
    public func bodylessDeclaredImportedHostPreservesPhysicalParamAnnotationsAcrossCR01(): Unit {
        let (f, host) = ImportedDefaultHostFixture()
        host.DestroyFuncBody()
        let pkg = BuildArenaPhase5BPackage(f.pkg)
        let id = pkg.typeArena.PreparedFunction(host)
        @Assert(!pkg.HasBody(id))
        let wire = ArenaPhase5BWirePackage(pkg)
        let decl = Phase5BFunctionNamed(wire, "importedDefaultHost")
        for (i in 0..2) {
            let helper = Phase5BFunctionNamed(wire, "defaultHelper${i}").FunctionId()
            let param = wire.metadata.funcs[helper].hostParam
            @Expect(ArenaValueIndex(param), UInt32(2 * i))
            @Expect(decl.ParameterDefault(param), helper)
        }
        ExpectDefaultHostLinks(Phase5BRoundTrip(wire))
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
    public func cffiDefaultEntryKeepsInternalDirectCalleeUnwrapped(): Unit {
        let f = Phase5BFixture()
        let (raw, rawEntry) = f.Define("internalC", cfunc: true)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(rawEntry)
        let (_, entry) = f.Define("callInternalC")
        entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), raw, FuncCallContext(), entry))
        f.Exit(entry)
        let pkg = f.Import()
        let count = pkg.typeArena.FunctionCount()
        pkg.EnsureGlobalUses(jobs: 2)
        let rebuilds = pkg.globalUsesRebuildCount
        ArenaCFFIFuncWrapper().RunOnPackage(pkg, jobs: 2)
        @Expect(pkg.typeArena.FunctionCount(), count)
        pkg.EnsureGlobalUses(jobs: 2)
        @Expect(pkg.globalUsesRebuildCount, rebuilds)
    }

    @TestCase
    public func cffiLambdaRetainsOriginalSignatureAndInternalLinkageAcrossCR01(): Unit {
        let f = Phase5BFixture()
        let captured = f.c.GetInt64Ty()
        let (raw, rawEntry) = f.Define("liftedC" + CFFI_FUNC_SUFFIX, parameters: [captured], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        raw.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        raw.SetOriginalLambdaInfo(FuncSigInfo(f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy(), isCFunc: true),
            funcName: "sourceLambda"))
        f.Exit(rawEntry)
        let (_, entry) = f.Define("takeCAddress")
        entry.AppendExpression(f.b.CreateDebug(f.c.GetUnitTy(), raw, "address", entry))
        f.Exit(entry)
        let imported = BuildArenaPhase5BPackage(f.pkg)
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(imported))
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        let result = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        let wrappers = ArrayList<FuncId>()
        for (fn in result.functions) {
            if (result.types.ReadFunction(fn.FunctionId()).isCFFIWrapper) { wrappers.add(fn.FunctionId()) }
        }
        @Assert(wrappers.size, 1)
        let wrapper = result.types.ReadFunction(wrappers[0])
        let extra = result.metadata.funcs[wrappers[0]]
        @Expect(wrapper.kind, UInt8(FuncKindIndex(FuncKind.LAMBDA)))
        @Expect(wrapper.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
        @Assert(extra.originalSig != ARENA_INVALID_ID)
        @Expect(result.types.ReadType(extra.originalSig).argLen, 1u32)
        @Expect(result.types.ReadType(wrapper.signature).argLen, 2u32)
    }

    @TestCase
    public func rawCLambdaPreservesOriginalLambdaInfoAcross5BRoundTrip(): Unit {
        let f = Phase5BFixture()
        let name = "liftedRaw" + CFFI_FUNC_SUFFIX
        let (raw, block) = f.Define(name, parameters: [f.c.GetInt64Ty()], cfunc: true)
        raw.SetFuncKind(FuncKind.LAMBDA)
        raw.AddGenericTypeParam(f.c.GetGenericTy("Lifted"))
        let original = f.c.GetGenericTy("Original")
        let signature = f.c.GetFuncTy(ArrayList<Type>([original]), f.c.GetUnitTy(), isCFunc: true)
        raw.SetOriginalLambdaInfo(FuncSigInfo(signature, funcName: "sourceLambda",
            genericTypeParams: ArrayList<GenericType>([original])))
        f.Exit(block)
        let before = ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(f.pkg))
        for (wire in [before, Phase5BRoundTrip(before)]) {
            let id = Phase5BFunctionNamed(wire, name).FunctionId()
            let extra = wire.metadata.funcs[id]
            @Expect(wire.types.ReadString(extra.originalName), "sourceLambda")
            @Assert(extra.originalGenerics.len, 1u32)
            let generic = wire.types.DeclarationIdAt(extra.originalGenerics, 0)
            let lowered = wire.types.DeclarationIdAt(wire.types.ReadFunction(id).genericParams, 0)
            @Expect(generic != lowered)
            @Expect(wire.types.TypeArgument(extra.originalSig, 0), generic)
            @Expect(wire.types.ReadType(extra.originalSig).flags & 2u16, 2u16)
        }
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
        @Expect(ArenaAnnotationChecker(pkg, BasicDiagnosticEngine()).Run(declarations: Some(f.pkg)), true)
        Phase5BBody(pkg, fn).Freeze(verify: true)
    }

    private func ParameterOnlyAnnotationFixture(): Phase5BFixture {
        let f = Phase5BFixture()
        let kinds = f.b.CreateEnumDef("std.core", "AnnotationKind")
        kinds.SetSrcCodeIdentifier("AnnotationKind")
        f.pkg.AddImportedEnum(kinds)
        let kind = f.c.GetEnumTy(kinds, ArrayList<Type>())
        kinds.SetType(kind)
        kinds.AddCtor(EnumCtorInfo("Parameter", ArrayList<Type>(), funcType: Some(f.c.GetFuncTy(ArrayList<Type>(), kind))))
        let annotation = f.b.CreateClassDef(f.pkg.GetName(), "ParameterOnly", "ParameterOnly")
        f.pkg.AddClass(annotation)
        annotation.SetType(f.c.GetClassTy(annotation, ArrayList<Type>()))
        let (initializer, entry) = f.Define("initAnnotationTarget")
        let target = f.b.CreateGlobalVar(f.c.GetRefTy(kind), "annotationTarget")
        target.SetInitFunc(initializer)
        annotation.SetAnnotationTargets(ArrayList<GlobalVar>([target]))
        let selector = f.b.CreateConstant(f.c.GetUInt32Ty(), IntLiteral(0), entry)
        entry.AppendExpression(selector)
        let cast = f.b.CreateClassStaticCast(kind, selector.GetResult().getOrThrow(), entry)
        entry.AppendExpression(cast)
        entry.AppendExpression(f.b.CreateStore(cast.GetResult().getOrThrow(), target, entry))
        f.Exit(entry)
        return f
    }

    @TestCase
    public func annotationCheckerReportsParameterOnlyAnnotationOnFunctionAcrossImports(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let (fn, block) = f.Define("badAnnotationTarget", parameters: [f.c.GetInt64Ty()])
        let sources = BasicSourceManager()
        let path = "phase5b_annotation.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly func annotated() {}"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let instance = CustomAnnoInstance("ParameterOnly", ArrayList<String>(), loc)
        fn.SetAnnoInfo(AnnoInfo("none", ArrayList<CustomAnnoInstance>([instance])))
        fn.GetParam(0).SetAnnoInfo(AnnoInfo("none", ArrayList<CustomAnnoInstance>([instance])))
        f.Exit(block)
        let imported = BuildArenaPhase5BPackage(f.pkg)
        let decoded = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(imported)))
        for (pkg in [imported, decoded]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(pkg, diag).Run(), false)
            @Expect(diag.GetErrorCount(), 1)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
        }
    }

    @TestCase
    public func boxRecursiveEnumCtorPreservesIllegalAnnotationDiagnosticAndExport(): Unit {
        let f = ParameterOnlyAnnotationFixture()
        let recursive = f.b.CreateEnumDef(f.pkg.GetName(), "Recursive")
        recursive.SetSrcCodeIdentifier("Recursive")
        f.pkg.AddEnum(recursive)
        let enumType = f.c.GetEnumTy(recursive, ArrayList<Type>())
        recursive.SetType(enumType)
        let sources = BasicSourceManager()
        let path = "phase5b_recursive_enum.cj"
        let file = UInt32(sources.AddSource(path, "@ParameterOnly Next(Recursive)"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 15))
        let annotation = CustomAnnoInstance("ParameterOnly", ArrayList<String>(["argument"]), loc)
        let payload = ArrayList<Type>([enumType])
        recursive.AddCtor(EnumCtorInfo("Next", payload, funcType: Some(f.c.GetFuncTy(payload, enumType)),
            annoInfo: AnnoInfo("none", ArrayList<CustomAnnoInstance>([annotation]))))
        let imported = BuildArenaPhase5BPackage(f.pkg)
        let pkg = ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(imported)))
        let constructor = { current: ChirArenaPackage =>
            let types = current.typeArena
            for (id in current.definitions) {
                let def = types.ReadDefinition(id)
                if (types.ReadString(def.sourceName) == "Recursive") { return types.DeclarationIdAt(def.constructors, 0) }
            }
            throw IllegalArgumentException("missing recursive enum")
        }
        let before = constructor(pkg)
        @Assert(pkg.wireMetadata.ctors[before].instances.len, 1u32)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Assert(before != constructor(pkg))
        let signature = pkg.typeArena.ReadEnumConstructor(constructor(pkg)).signature
        let payloadType = pkg.typeArena.TypeArgument(signature, 0)
        @Expect(ArenaTypeIs(pkg.typeArena, ArenaStripRefs(pkg.typeArena, payloadType), TypeKind.TYPE_BOXTYPE))
        let boxed = constructor(pkg)
        ArenaBoxRecursionValueType().RunOnPackage(pkg)
        @Expect(constructor(pkg), boxed)
        for (current in [pkg, ChirArenaPackage.BuildFromWirePackage(Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg)))]) {
            let diag = BasicDiagnosticEngine()
            diag.SetSourceManager(sources)
            @Expect(ArenaAnnotationChecker(current, diag).Run(), false)
            let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
            @Assert(reports.size, 1)
            @Expect(reports[0].GetBegin(), ToRangeIfNotZero(loc)[1].begin)
            let extra = current.wireMetadata.ctors[constructor(current)]
            let instances = current.wireMetadata.Anno(current.typeArena, extra).GetCustomAnnoInstances()
            @Assert(instances.size, 1)
            @Expect(instances[0].GetArgValues().toArray(), ["argument"])
        }
    }

    @TestCase
    public func sanitizerStackDepthInstrumentsFunctionEntry(): Unit {
        let f = Phase5BFixture()
        let (fn, entry) = f.Define("stackProbe")
        f.Exit(entry)
        f.pkg.SetPackageInitFunc(fn)
        let pkg = f.Import()
        let options = GlobalOptions()
        options.sancovOption.stackDepth = true
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()), true)
        let body = Phase5BBody(pkg, fn).Freeze(verify: true)
        @Expect(Phase5BKinds(body, Phase5BEntry(body)), [ExprKindIndex(ExprKind.APPLY), ExprKindIndex(ExprKind.EXIT)])
        let call = body.ReadBlock(Phase5BEntry(body)).firstExpr
        let callee = body.ReadValue(body.Operand(call, 0)).meta
        @Expect(ArenaSymbolName(pkg.typeArena, pkg.typeArena.ReadFunction(callee).name), "__cj_sancov_update_stack_depth")
    }

    @TestCase
    public func sanitizerCountersHaveInitializerBodies(): Unit {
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
        @Expect(ArenaSanitizerCoverage(options).RunOnPackage(arena, BasicDiagnosticEngine()), true)
        let actual = Phase5BBody(arena, fn).Freeze(verify: true)
        @Expect(actual.ReadBlock(Phase5BEntry(actual)).exprCount > 1)
        let initialize = Phase5BBody(arena, packageInit).Freeze(verify: true)
        @Expect(initialize.ReadBlock(Phase5BEntry(initialize)).exprCount > 3)
        @Expect(arena.globals.size, 4)
        for (id in arena.globals) {
            let row = arena.typeArena.ReadGlobal(id)
            if (id == arena.typeArena.PreparedGlobal(flag)) { continue }
            let body = arena.GetBody(row.initializer).getOrThrow().Freeze(verify: true)
            @Expect(Phase5BKinds(body, Phase5BEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
        }
    }

    @TestCase
    public func sanitizerExportsCounterAddedToCR01Package(): Unit {
        let f = Phase5BFixture()
        let (_, entry) = f.Define("wireInstrumented")
        f.Exit(entry)
        let (initializer, block) = f.Define("packageInit")
        let flag = f.b.CreateGlobalVar(f.c.GetRefTy(f.c.GetBoolTy()), GV_PKG_INIT_ONCE_FLAG,
            srcCodeIdentifier: GV_PKG_INIT_ONCE_FLAG)
        let yes = f.b.CreateConstant(f.c.GetBoolTy(), BoolLiteral(true), block)
        block.AppendExpression(yes)
        block.AppendExpression(f.b.CreateStore(yes.GetResult().getOrThrow(), flag, block))
        f.Exit(block)
        f.pkg.SetPackageInitFunc(initializer)
        let decoded = Phase5BRoundTrip(f.Import().ToWirePackage())
        let pkg = ChirArenaPackage.BuildFromWirePackage(decoded)
        let options = GlobalOptions()
        options.sancovOption.tracePCGuard = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, BasicDiagnosticEngine()))
        let out = Phase5BRoundTrip(ArenaPhase5BWirePackage(pkg))
        @Expect(out.globals.size, decoded.globals.size + 1)
        let body = Phase5BFunctionNamed(out, "wireInstrumented").Freeze(verify: true)
        let counter = out.globals[1]
        let row = out.types.ReadGlobal(counter)
        @Expect(ArenaSymbolName(out.types, row.name), "sancov$_pc_guard")
        @Expect(row.initializerKind, 2u8)
        let exported = ChirArenaPackage.BuildFromWirePackage(out)
        exported.RebuildGlobalUses()
        @Expect(exported.globalUses[counter].any({ use => use[0] == body.FunctionId() }))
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
        let arenaDiag = BasicDiagnosticEngine()
        arenaDiag.SetSourceManager(sources)
        let arenaHeap = ArenaNoHeapAllocChecker(arenaDiag)
        arenaHeap.RunOnPackage(arena)
        let arenaBarrierDiag = BasicDiagnosticEngine()
        arenaBarrierDiag.SetSourceManager(sources)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(arenaBarrierDiag)
        arenaBarrier.RunOnPackage(arena)
        for (_ in 0..2) {
            arenaHeap.CheckFunction(id, Some(expr), "allocation")
            arenaBarrier.CheckFunction(id, Some(expr))
        }
        arenaHeap.CheckFunction(outside, None, "allocation")
        arenaBarrier.CheckFunction(outside, None)
        @Expect(arenaDiag.GetErrorCount(), 1)
        @Expect(arenaBarrierDiag.GetErrorCount(), 1)
    }

    @TestCase
    public func runtimeCheckersSkipDeclarationOnlyCalleesAndSortDeferredSitesByLocation(): Unit {
        let f = Phase5BFixture()
        let (root, entry) = f.Define("runtimeRoot")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let signature = f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy())
        let declaration = f.b.CreateFunction(signature, "declarationOnly", packageName: f.pkg.GetName())
        let (leaf, block) = f.Define("runtimeLeaf")
        let sources = BasicSourceManager()
        let path = "phase5b_runtime.cj"
        let file = UInt32(sources.AddSource(path, "one\ntwo\nthree\nfour\nfive\n"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 2))
        for (fn in [root, leaf, declaration]) {
            fn.SetDebugLocation(loc)
            fn.SetPropLocation(loc)
        }
        leaf.SetDebugLocationInfoForWarning(DebugLocation(path, file, Position(4, 1), Position(4, 2)))
        for (callee in [declaration, leaf]) {
            entry.AppendExpression(f.b.CreateApply(f.c.GetUnitTy(), callee, FuncCallContext(), entry))
        }
        let later = f.b.CreateConstant(f.c.GetInt64Ty(), IntLiteral(1), block)
        later.SetDebugLocation(DebugLocation(path, file, Position(2, 1), Position(2, 2)))
        later.SetDebugLocationInfoForWarning(DebugLocation(path, file, Position(5, 1), Position(5, 2)))
        let earlier = f.b.CreateConstant(f.c.GetInt64Ty(), IntLiteral(2), block)
        earlier.SetDebugLocation(DebugLocation(path, file, Position(3, 1), Position(3, 2)))
        block.AppendExpression(later)
        block.AppendExpression(earlier)
        f.Exit(entry)
        f.Exit(block)
        let imported = BuildArenaPhase5BPackage(f.pkg)
        let decoded = Phase5BRoundTrip(ArenaPhase5BWirePackage(imported))
        let rootId = Phase5BFunctionNamed(decoded, "runtimeRoot").FunctionId()
        var decodedRoot = decoded.types.ReadFunction(rootId)
        // CR01 serializes only FAST_NATIVE from the high function attributes.
        decodedRoot.attrHigh |= ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER_REC)
        decoded.types.SetFunction(rootId, decodedRoot)
        for (pkg in [imported, ChirArenaPackage.BuildFromWirePackage(decoded)]) {
            let wire = pkg.ToWirePackage()
            let body = Phase5BFunctionNamed(wire, "runtimeLeaf")
            let id = body.FunctionId()
            let declId = Phase5BFunctionNamed(wire, "declarationOnly").FunctionId()
            let first = body.ReadBlock(Phase5BEntry(body)).firstExpr
            let second = body.ReadLink(first).next
            let heapDiag = BasicDiagnosticEngine()
            heapDiag.SetSourceManager(sources)
            let heap = ArenaNoHeapAllocChecker(heapDiag)
            let barrierDiag = BasicDiagnosticEngine()
            barrierDiag.SetSourceManager(sources)
            let barrier = ArenaNoWriteBarrierRecChecker(barrierDiag)
            heap.RunOnPackage(pkg)
            barrier.RunOnPackage(pkg)
            heap.BeginDeferredReports()
            barrier.BeginDeferredReports()
            heap.CheckFunction(declId, None, "allocation")
            barrier.CheckFunction(declId, None)
            heap.CheckFunction(id, None, "allocation")
            barrier.CheckFunction(id, None)
            for (site in [first, second]) {
                heap.CheckFunction(id, Some(site), "allocation")
                barrier.CheckFunction(id, Some(site))
            }
            heap.FlushDeferredReports()
            barrier.FlushDeferredReports()
            for (diag in [heapDiag, barrierDiag]) {
                @Expect(diag.GetErrorCount(), 3)
                let reports = diag.GetCategoryDiagnostic(DiagCategory.CHIR)
                @Expect(reports.map({ report => report.GetBegin().line }), [5i64, 4i64, 3i64])
            }
        }
    }
}
