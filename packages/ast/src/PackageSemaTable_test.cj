package cjcj::ast

import std.collection.ArrayList
import std.sync.{Barrier, Mutex}
import std.unittest.*
import std.unittest.testmacro.*

private let semaFlags = [
    SemaFlag.isConst, SemaFlag.isBaseFunc, SemaFlag.isInFlowExpr, SemaFlag.isTupleAccess,
    SemaFlag.isAlone, SemaFlag.compilerAddedTyArgs, SemaFlag.isExposedAccess, SemaFlag.isPattern,
    SemaFlag.isThis, SemaFlag.isSuper, SemaFlag.needRuntimeTypeCheck, SemaFlag.matchBeforeRuntime
]

// The package and file are serial. Each body's rows get consecutive real package IDs.
private class SemaFixture {
    let ctx: ASTContext
    let nodes: Array<Node>
    let table: PackageSemaTable

    init(bodyCount: Int32, bodySize: Int64) {
        let pkg = Package("semaTable")
        let file = File()
        pkg.files.add(file)
        let parsed = ArrayList<Node>()
        parsed.add(pkg)
        parsed.add(file)
        for (i in 0..Int64(bodyCount) * bodySize) {
            let node = VarDecl()
            if (i % 2 == 0) { node.EnableAttr(Attribute.PUBLIC) }
            file.decls.add(node)
            parsed.add(node)
        }
        ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        nodes = parsed.toArray()
        let slots = Array<Int32>(nodes.size, { i =>
            if (i < 2) { PackageSemaTable.SERIAL_SLOT } else { Int32((i - 2) / bodySize) }
        })
        table = PackageSemaTable(ctx, nodes, slots, bodyCount)
        ctx.semaTable = Some(table)
    }
}

// Distinct payloads per row detect key and bucket aliasing on every lookup.
private class SemaPayload {
    let ty = Ty(TypeKind.TYPE_INT64)
    let target = VarDecl()
    let callee = FuncDecl()
    let desugared = RefExpr()
    let mapped = RefExpr()
    let number = ConstNumValue()

    private let pattern: UInt16
    private let mode: ASTMode

    init(seed: Int64) {
        pattern = UInt16((seed * 257 + 4095) % 4096)
        mode = if (seed % 2 == 0) { ASTMode.HALF } else { ASTMode.FULL }
    }

    private func Enabled(bit: Int64): Bool { (pattern & (1u16 << UInt16(bit))) != 0 }

    func Write(table: PackageSemaTable, node: Node): Unit {
        table.SetTy(node, ty)
        table.SetAttr(node, Attribute.PUBLIC, Enabled(1))
        table.SetAttr(node, Attribute.DOES_NOT_THROW, Enabled(2))
        table.SetResolvedMode(node, mode)
        for (bit in 0..semaFlags.size) { table.SetFlag(node, semaFlags[bit], Enabled(bit)) }
        table.SetDesugarExpr(node, desugared)
        table.SetTarget(node, target)
        table.SetCallInfo(node, CallResolution(callee, CallKind.CALL_DECLARED_FUNCTION))
        table.SetNameRefInfo(node, NameRefResolution(callOrPattern: mapped, matchedParentTy: ty))
        table.SetConstNumValue(node, number)
        table.SetMapExpr(node, mapped)
        table.SetSymbolTarget(node, callee)
    }

    func Check(table: PackageSemaTable, node: Node): Unit {
        @Assert(refEq(table.GetTy(node).getOrThrow(), ty))
        @Expect(table.TestAttr(node, Attribute.PUBLIC), Enabled(1))
        @Expect(table.TestAttr(node, Attribute.DOES_NOT_THROW), Enabled(2))
        @Expect(table.GetResolvedMode(node) == mode)
        for (bit in 0..semaFlags.size) { @Expect(table.GetFlag(node, semaFlags[bit]), Enabled(bit)) }
        @Assert(refEq(table.GetDesugarExpr(node).getOrThrow(), desugared))
        @Assert(refEq(table.GetTarget(node).getOrThrow(), target))
        let call = table.GetCallInfo(node).getOrThrow()
        @Expect(refEq(call.resolvedFunction.getOrThrow(), callee))
        @Expect(call.callKind == CallKind.CALL_DECLARED_FUNCTION)
        let name = table.GetNameRefInfo(node).getOrThrow()
        @Expect(refEq(name.callOrPattern.getOrThrow(), mapped))
        @Expect(refEq(name.matchedParentTy.getOrThrow(), ty))
        @Assert(refEq(table.GetConstNumValue(node).getOrThrow(), number))
        @Assert(refEq(table.GetMapExpr(node).getOrThrow(), mapped))
        @Assert(refEq(table.GetSymbolTarget(node).getOrThrow(), callee))
    }
}

private func semaWriteRejected(action: () -> Unit): Bool {
    try { action() } catch (_: IllegalStateException) { return true }
    return false
}

@Test
class PackageSemaTableTest {
    @TestCase
    func referenceTargetsPublishToConcurrentOptionalReaders(): Unit {
        let refs = Array<Reference>(128, { _ => Reference() })
        let start = Barrier(2)
        let writer = spawn {
            Array<ArrayList<Option<Decl>>>(refs.size, { i =>
                start.wait()
                refs[i].targets
            })
        }
        let reader = spawn {
            Array<Option<ArrayList<Option<Decl>>>>(refs.size, { i =>
                start.wait()
                refs[i].GetTargetsOrNone()
            })
        }
        let published = writer.get()
        let observed = reader.get()
        for (i in 0..refs.size) {
            if (let Some(list) <- observed[i]) { @Expect(refEq(list, published[i])) }
            @Expect(refEq(refs[i].GetTargetsOrNone().getOrThrow(), published[i]))
        }
    }

    @TestCase
    func unattachedResolvedModeRequiresOwnershipAndCommitsAfterJoin(): Unit {
        let ctx = ASTContext(Package("mode"))
        let root = RefExpr()
        ctx.AssignNodeId(root)
        let results = BodyTypeckResults(root, 0, 1, 0, [0i32])
        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                root.resolvedMode = ASTMode.HALF
                @Expect(root.resolvedMode == ASTMode.HALF)
            })
        })
        @Expect(root.resolvedMode == ASTMode.NOT)
        results.ApplyToAST()
        @Expect(root.resolvedMode == ASTMode.HALF)
    }

    @TestCase
    func workerRejectsForeignResolvedModeButAllowsFreshSyntax(): Unit {
        let f = SemaFixture(1, 1)
        let shared = RefExpr()
        let root = f.nodes[2]
        let results = BodyTypeckResults(root, Int64(root.nodeId.raw), 1, 0, [-1i32, -1i32, 0i32])
        f.table.RunBodyWorkers({ =>
            let worker = spawn {
                try (guard = f.table.BeginSlotWrite(0)) {
                    results.Run<Unit>({ =>
                        let fresh = RefExpr()
                        fresh.resolvedMode = ASTMode.HALF
                        @Expect(fresh.resolvedMode == ASTMode.HALF)
                        var rejected = false
                        try { shared.resolvedMode = ASTMode.FULL } catch (_: ForeignBodyWriteException) {
                            rejected = true
                        }
                        @Expect(rejected)
                    })
                }
            }
            worker.get()
        })
        @Expect(shared.resolvedMode == ASTMode.NOT)
    }

    @TestCase
    func joinedPackageLazyReadsIgnoreAnotherPackagesBodyPhase(): Unit {
        let active = SemaFixture(1, 1)
        let pkg = Package("joined")
        let file = File()
        let decl = VarDecl()
        let ref = RefExpr()
        decl.initializer = Some(ref)
        file.decls.add(decl)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let slots = Array<Int32>(nodes.size, { i => if (i < Int64(decl.nodeId.raw)) { -1 } else { 0 } })
        let joined = ctx.AttachPackageSemaTable(nodes, slots, 1)
        joined.RunBodyWorkers({ =>
            let worker = spawn {
                try (guard = joined.BeginSlotWrite(0)) {
                    joined.SetConstNumValue(ref, None)
                    joined.SetNameRefInfo(ref, NameRefResolution())
                }
            }
            worker.get()
        })
        let source = RefExpr()
        source.constNumValue.asBoolean = false
        let bodyRoot = active.nodes[2]
        let results = BodyTypeckResults(bodyRoot, Int64(bodyRoot.nodeId.raw), 1, 0, [-1i32, -1i32, 0i32])
        active.table.RunBodyWorkers({ =>
            let worker = spawn {
                try (guard = active.table.BeginSlotWrite(0)) {
                    results.Run<Unit>({ =>
                        @Assert(IsBodySemaWorker())
                        var copyRejected = false
                        var typesRejected = false
                        try { ref.CopyConstNumValueFrom(source) } catch (_: ForeignBodyWriteException) {
                            copyRejected = true
                        }
                        try { let _ = ref.instantiationTypes } catch (_: ForeignBodyWriteException) {
                            typesRejected = true
                        }
                        @Expect(copyRejected)
                        @Expect(typesRejected)
                    })
                }
            }
            worker.get()
            @Expect(ref.GetConstNumValue().isNone())
            @Expect(ref.GetInstantiationTypesOrNone().isNone())
            let first = spawn { (ref.constNumValue, ref.instantiationTypes) }
            let second = spawn { (ref.constNumValue, ref.instantiationTypes) }
            let (number, types) = first.get()
            let (otherNumber, otherTypes) = second.get()
            @Expect(refEq(number, otherNumber) && refEq(types, otherTypes))
            @Expect(refEq(ref.GetConstNumValue().getOrThrow(), number))
            @Expect(refEq(ref.GetInstantiationTypesOrNone().getOrThrow(), types))
        })
    }

    @TestCase
    func replacingAttachedReferencesPreservesBothTargets(): Unit {
        let pkg = Package("replacingRefs")
        let file = File()
        let decl = VarDecl()
        let expr = RefExpr()
        let ty = RefType()
        decl.initializer = Some(expr)
        decl.typeNode = Some(ty)
        file.decls.add(decl)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let slots = Array<Int32>(nodes.size, repeat: PackageSemaTable.SERIAL_SLOT)
        let table = ctx.AttachPackageSemaTable(nodes, slots, 0)
        let a = VarDecl()
        let b = VarDecl()
        let oldExprRef = expr.ref
        let oldTypeRef = ty.ref
        oldExprRef.target = Some(a)
        oldTypeRef.target = Some(a)
        @Assert(refEq(table.GetTarget(expr).getOrThrow(), a))
        @Assert(refEq(table.GetTarget(ty).getOrThrow(), a))
        let newExprRef = Reference()
        let newTypeRef = Reference()
        newExprRef.target = Some(b)
        newTypeRef.target = Some(b)
        expr.ref = newExprRef
        ty.ref = newTypeRef
        @Expect(refEq(expr.GetTarget().getOrThrow(), b))
        @Expect(refEq(oldExprRef.target.getOrThrow(), a))
        @Expect(refEq(ty.GetTarget().getOrThrow(), b))
        @Expect(refEq(oldTypeRef.target.getOrThrow(), a))
    }

    @TestCase
    func transferringAttachedReferencesPreservesBothTargets(): Unit {
        let pkg = Package("transferringRefs")
        let file = File()
        let src = VarDecl()
        let dst = VarDecl()
        let srcExpr = RefExpr()
        let dstExpr = RefExpr()
        let srcType = RefType()
        let dstType = RefType()
        src.initializer = Some(srcExpr)
        dst.initializer = Some(dstExpr)
        src.typeNode = Some(srcType)
        dst.typeNode = Some(dstType)
        file.decls.add(src)
        file.decls.add(dst)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let slots = Array<Int32>(nodes.size, repeat: PackageSemaTable.SERIAL_SLOT)
        let table = ctx.AttachPackageSemaTable(nodes, slots, 0)
        table.SetTarget(srcExpr, Some(src))
        table.SetTarget(srcType, Some(src))
        table.SetTarget(dstExpr, Some(dst))
        table.SetTarget(dstType, Some(dst))
        let oldExprRef = dstExpr.ref
        let oldTypeRef = dstType.ref
        @Assert(refEq(srcExpr.GetTarget().getOrThrow(), src))
        @Assert(refEq(srcType.GetTarget().getOrThrow(), src))

        dstExpr.ref = srcExpr.ref
        dstType.ref = srcType.ref

        @Expect(refEq(dstExpr.ref, srcExpr.ref) && SameBodyReference(dstExpr.GetTarget(), Some<Decl>(src)))
        @Expect(refEq(dstType.ref, srcType.ref) && SameBodyReference(dstType.GetTarget(), Some<Decl>(src)))
        @Expect(refEq(oldExprRef.target.getOrThrow(), dst))
        @Expect(refEq(oldTypeRef.target.getOrThrow(), dst))
    }

    @TestCase
    func attachedGettersReadWorkerFactsWithoutAstWriteBack(): Unit {
        let pkg = Package("attached")
        let file = File()
        let left = VarDecl()
        let right = VarDecl()
        let call = CallExpr()
        let ref = RefExpr()
        left.initializer = Some(call)
        right.initializer = Some(ref)
        ref.EnableAttr(Attribute.PUBLIC)
        file.decls.add(left)
        file.decls.add(right)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let slots = Array<Int32>(nodes.size, { i =>
            if (i < Int64(left.nodeId.raw)) { -1i32 }
            else if (i < Int64(right.nodeId.raw)) { 0i32 }
            else { 1i32 }
        })
        let table = ctx.AttachPackageSemaTable(nodes, slots, 2)
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let callee = FuncDecl()
        let rewrite = RefExpr()
        let mapped = RefExpr()
        let pattern = TypeAliasDecl()
        let symbol = Symbol("ref", node: ref)
        let staged = Barrier(2)
        let inspected = Barrier(2)
        table.RunBodyWorkers({ =>
            let first = spawn {
                try (guard = table.BeginSlotWrite(0)) {
                    call.resolvedFunction = Some(callee)
                    call.callKind = CallKind.CALL_DECLARED_FUNCTION
                    staged.wait()
                    try {
                        @Expect(ref.TyKind(), TypeKind.TYPE_INITIAL)
                        @Expect(ref.TestAttr(Attribute.PUBLIC))
                        @Expect(ref.resolvedMode == ASTMode.NOT)
                        @Expect(ref.mapExpr.isNone() && ref.ref.target.isNone() && ref.symbol.isNone())
                    } finally { inspected.wait() }
                }
            }
            let second = spawn {
                try (guard = table.BeginSlotWrite(1)) {
                    ref.SetTy(ty)
                    ref.DisableAttr(Attribute.PUBLIC)
                    ref.resolvedMode = ASTMode.FULL
                    ref.isAlone = false
                    ref.ref.target = Some(left)
                    ref.symbol = Some(symbol)
                    table.SetSymbolTarget(ref, Some(left))
                    ref.desugarExpr = Some(rewrite)
                    ref.mapExpr = Some(mapped)
                    ref.aliasTarget = Some(pattern)
                    ref.instantiationTypes.add(ty)
                    ref.constNumValue.asInt = IntLiteral(42i64, TypeKind.TYPE_INT64, false)
                    staged.wait()
                    try {
                        @Expect(call.resolvedFunction.isNone() && call.callKind == CallKind.CALL_INVALID)
                        @Expect(refEq(ref.GetTy().getOrThrow(), ty))
                        @Expect(!ref.TestAttr(Attribute.PUBLIC) && !ref.isAlone)
                    } finally { inspected.wait() }
                }
            }
            first.get()
            second.get()
        })
        @Assert(refEq(pkg.semaTable.getOrThrow(), table))
        @Expect(refEq(ref.GetTy().getOrThrow(), table.GetTy(ref).getOrThrow()))
        @Expect(!ref.TestAttr(Attribute.PUBLIC) && ref.resolvedMode == ASTMode.FULL && !ref.isAlone)
        @Assert(refEq(ref.mapExpr.getOrThrow(), mapped))
        @Expect(refEq(ref.desugarExpr.getOrThrow(), rewrite))
        @Expect(refEq(ref.ref.target.getOrThrow(), left))
        @Expect(refEq(ref.symbol.getOrThrow(), symbol))
        @Expect(refEq(symbol.target.getOrThrow(), left))
        @Expect(refEq(table.GetSymbolTarget(ref).getOrThrow(), left))
        @Expect(refEq(ref.aliasTarget.getOrThrow(), pattern))
        let firstReader = spawn { (ref.constNumValue.asInt.`Int64`(), ref.instantiationTypes[0], call.constNumValue) }
        let secondReader = spawn { call.constNumValue }
        let (number, argument, lazyNumber) = firstReader.get()
        @Expect(number, 42)
        @Expect(refEq(argument, ty))
        @Expect(refEq(lazyNumber, secondReader.get()))
        @Expect(refEq(call.resolvedFunction.getOrThrow(), callee))
        @Expect(call.callKind == CallKind.CALL_DECLARED_FUNCTION)
        let synthetic = RefExpr()
        synthetic.SetTy(ty)
        ctx.AssignNodeId(synthetic)
        @Expect(Int64(synthetic.nodeId.raw), table.nodeCount)
        @Expect(refEq(table.GetTy(synthetic).getOrThrow(), ty))
        synthetic.ref.target = Some(right)
        @Expect(refEq(table.GetTarget(synthetic).getOrThrow(), right))
        // Read the original fields after taking the table out of the accessor path.
        ref.semaStorage = None
        call.semaStorage = None
        @Expect(ref.TyKind(), TypeKind.TYPE_INITIAL)
        @Expect(ref.TestAttr(Attribute.PUBLIC) && ref.resolvedMode == ASTMode.NOT && ref.isAlone)
        @Expect(ref.mapExpr.isNone() && ref.desugarExpr.isNone() && ref.ref.target.isNone() && ref.symbol.isNone())
        @Expect(ref.aliasTarget.isNone() && !ref.HasInstantiationTypes())
        @Expect(ref.GetConstNumValue().isNone() && symbol.target.isNone())
        @Expect(call.resolvedFunction.isNone() && call.callKind == CallKind.CALL_INVALID)
    }

    @TestCase
    func attachedRollbackRestoresBaselineAndAllowsIdenticalRecheck(): Unit {
        let pkg = Package("rollback")
        let file = File()
        let decl = VarDecl()
        let ref = RefExpr()
        let baselineTy = PrimitiveTy(TypeKind.TYPE_INT32)
        let workerTy = PrimitiveTy(TypeKind.TYPE_INT64)
        decl.initializer = Some(ref)
        ref.SetTy(baselineTy)
        ref.EnableAttr(Attribute.PUBLIC)
        ref.ref.target = Some(decl)
        ref.instantiationTypes.add(baselineTy)
        let savedTypes = ref.instantiationTypes
        pkg.files.add(file)
        file.decls.add(decl)
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let start = Int64(decl.nodeId.raw)
        let slots = Array<Int32>(nodes.size, { i => if (i < start) { -1 } else { 0 } })
        let rewrite = RefExpr()
        let table = ctx.AttachPackageSemaTable(nodes, slots, 1)
        let check = { discard: Bool =>
            let worker = spawn {
                try (guard = table.BeginSlotWrite(0)) {
                    ref.SetTy(workerTy)
                    ref.DisableAttr(Attribute.PUBLIC)
                    ref.resolvedMode = ASTMode.HALF
                    ref.isConst = true
                    ref.ref.target = None
                    ref.desugarExpr = Some(rewrite)
                    ref.ClearInstantiationTypes()
                    ref.instantiationTypes.add(workerTy)
                    @Expect(refEq(ref.GetTy().getOrThrow(), workerTy))
                    @Expect(!ref.TestAttr(Attribute.PUBLIC) && ref.resolvedMode == ASTMode.HALF && ref.isConst)
                    @Expect(ref.ref.target.isNone() && refEq(ref.desugarExpr.getOrThrow(), rewrite))
                    @Expect(refEq(ref.instantiationTypes[0], workerTy))
                    if (discard) { table.ClearRange(0, start, nodes.size - start, nodes, nodeOffset: start) }
                }
            }
            worker.get()
        }
        table.RunBodyWorkers({ => check(true) })
        @Expect(table.GetDesugarExpr(ref).isNone() && table.GetNameRefInfo(ref).isNone())
        @Expect(refEq(ref.GetTy().getOrThrow(), baselineTy))
        @Expect(ref.TestAttr(Attribute.PUBLIC) && ref.resolvedMode == ASTMode.NOT && !ref.isConst)
        @Expect(refEq(ref.ref.target.getOrThrow(), decl) && ref.desugarExpr.isNone())
        @Expect(refEq(ref.GetInstantiationTypesOrNone().getOrThrow()[0], baselineTy))
        @Expect(refEq(savedTypes[0], baselineTy))
        table.RunBodyWorkers({ => check(false) })
        @Expect(refEq(ref.GetTy().getOrThrow(), workerTy))
        @Expect(!ref.TestAttr(Attribute.PUBLIC) && ref.resolvedMode == ASTMode.HALF && ref.isConst)
        @Expect(ref.ref.target.isNone() && refEq(ref.desugarExpr.getOrThrow(), rewrite))
        @Expect(refEq(ref.instantiationTypes[0], workerTy))
        @Expect(savedTypes.isEmpty())
        ref.ClearInstantiationTypes()
        ref.CopyConstNumValueFrom(RefExpr())
        let firstReader = spawn { (ref.instantiationTypes, ref.constNumValue) }
        let secondReader = spawn { (ref.instantiationTypes, ref.constNumValue) }
        let (firstList, firstNumber) = firstReader.get()
        let (secondList, secondNumber) = secondReader.get()
        @Expect(firstList.isEmpty() && refEq(firstList, secondList))
        @Expect(refEq(firstNumber, secondNumber) && refEq(table.GetConstNumValue(ref).getOrThrow(), firstNumber))
    }

    @TestCase
    func concurrentBodiesPublishDirectlyIntoPackage(): Unit {
        let width: Int64 = 32
        let f = SemaFixture(4, width)
        let values = Array<SemaPayload>(f.nodes.size, { i => SemaPayload(i) })
        values[0].Write(f.table, f.nodes[0])
        let contexts = Array<ASTContext>(4, { _ => f.ctx.ForkForBodyOverlay() })
        let start = Barrier(4)
        let workers = Array<Future<Unit>>(4, { slot =>
            spawn {
                let table = contexts[slot].GetSemaTable().getOrThrow()
                try (guard = table.BeginSlotWrite(Int32(slot))) {
                    start.wait()
                    for (offset in 0..width) {
                        let i = 2 + slot * width + offset
                        values[i].Write(table, f.nodes[i])
                    }
                }
            }
        })
        for (worker in workers) { worker.get() }
        values[0].Check(f.table, f.nodes[0])
        for (i in 2..f.nodes.size) {
            values[i].Check(f.table, f.nodes[i])
            @Expect(f.nodes[i].TestAttr(Attribute.PUBLIC), i % 2 == 0)
            @Expect(f.nodes[i].TestAttr(Attribute.DOES_NOT_THROW), false)
        }
    }

    @TestCase
    func crossSlotWritesAndInvalidBoundsAreRejected(): Unit {
        let f = SemaFixture(2, 1)
        let sibling = f.nodes[3]
        let value = SemaPayload(0)
        try (guard = f.table.BeginSlotWrite(1)) { value.Write(f.table, sibling) }
        let otherPackage = SemaFixture(2, 1)
        try (guard = f.table.BeginSlotWrite(0)) {
            value.Check(f.table, sibling)
            @Expect(semaWriteRejected({ => f.table.SetTy(sibling, None) }))
            @Expect(semaWriteRejected({ => f.table.SetAttr(sibling, Attribute.PUBLIC, true) }))
            @Expect(semaWriteRejected({ => f.table.SetResolvedMode(sibling, ASTMode.NOT) }))
            @Expect(semaWriteRejected({ => f.table.SetFlag(sibling, SemaFlag.isSuper, false) }))
            @Expect(semaWriteRejected({ => f.table.SetCallInfo(sibling, None) }))
            @Expect(semaWriteRejected({ => f.table.SetMapExpr(f.nodes[0], RefExpr()) }))
            @Expect(semaWriteRejected({ => f.table.SetTy(otherPackage.nodes[2], value.ty) }))
            @Expect(semaWriteRejected({ => let _ = f.table.GetTy(Node()) }))
            @Expect(semaWriteRejected({ => let _ = f.table.AllocSyntheticId(Node()) }))
            @Expect(semaWriteRejected({ => f.table.ClearRange(1, 3, 1, [sibling]) }))
            let duplicate = spawn { semaWriteRejected({ => try (other = f.table.BeginSlotWrite(0)) { () } }) }
            @Expect(duplicate.get())
        }
        @Expect(semaWriteRejected({ => let _ = f.table.BeginSlotWrite(2) }))
        @Expect(semaWriteRejected({ => f.table.ClearRange(1, Int64.Max, 1, [sibling]) }))
        value.Check(f.table, sibling)
    }

    @TestCase
    func misalignedSyntheticAllocationPreservesNextId(): Unit {
        let f = SemaFixture(0, 1)
        f.ctx.AssignNodeId(Node())
        let next = f.ctx.GetAssignedNodeCount()
        let fresh = Node()
        @Expect(semaWriteRejected({ => let _ = f.table.AllocSyntheticId(fresh) }))
        @Expect(fresh.astIdentity, 0u64)
        @Expect(f.ctx.GetAssignedNodeCount(), next)
        f.ctx.AssignNodeId(fresh)
        @Expect(Int64(f.ctx.GetNodeId(fresh).raw), next)
    }

    @TestCase
    func foreignSyntheticNodeRemainsAvailableToItsPackage(): Unit {
        let a = SemaFixture(0, 1)
        let pkg = Package("semaTable")
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let decl = VarDecl()
        decl.curFile = file
        file.decls.add(decl)
        @Assert(semaWriteRejected({ => let _ = a.table.AllocSyntheticId(decl) }))
        @Assert(decl.astIdentity, 0u64)
        @Expect(Int64(a.table.AllocSyntheticId(Node()).raw), a.table.nodeCount)

        let b = ASTContext(pkg)
        b.AssignPackageNodeIds(pkg)
        @Expect(b.GetNodeId(decl).raw, 2u32)
        @Expect(a.ctx.GetNodeId(decl).raw, NodeId.INVALID.raw)
    }

    @TestCase
    func bodyForkCannotConstructPackageTable(): Unit {
        let f = SemaFixture(0, 1)
        let slots = Array<Int32>(f.nodes.size, repeat: PackageSemaTable.SERIAL_SLOT)
        let fork = f.ctx.ForkForBodyOverlay()
        @Expect(semaWriteRejected({ => let _ = PackageSemaTable(fork, f.nodes, slots, 0) }))
    }

    @TestCase
    func nameRefTypeArgumentsSurviveInputAndSiblingMutations(): Unit {
        let f = SemaFixture(2, 1)
        let ty = Ty(TypeKind.TYPE_INT64)
        let args = ArrayList<Ty>([ty])
        let node = f.nodes[3]
        try (guard = f.table.BeginSlotWrite(1)) {
            f.table.SetNameRefInfo(node, NameRefResolution(instantiationTypes: args))
        }
        args.clear()
        try (guard = f.table.BeginSlotWrite(0)) {
            let copy = f.table.GetNameRefInfo(node).getOrThrow().instantiationTypes.getOrThrow()
            @Assert(copy.size, 1)
            @Expect(refEq(copy[0], ty))
            copy.clear()
        }
        let stored = f.table.GetNameRefInfo(node).getOrThrow().instantiationTypes.getOrThrow()
        @Assert(stored.size, 1)
        @Expect(refEq(stored[0], ty))
    }

    @TestCase
    func clearRangeRestoresParsedBodyAndPreservesSibling(): Unit {
        let f = SemaFixture(2, 3)
        let values = Array<SemaPayload>(f.nodes.size, { i => SemaPayload(i) })
        for (slot in 0..2) {
            try (guard = f.table.BeginSlotWrite(Int32(slot))) {
                for (offset in 0..3) {
                    let i = 2 + 3 * slot + offset
                    @Expect(f.table.TestAttr(f.nodes[i], Attribute.PUBLIC), i % 2 == 0)
                    values[i].Write(f.table, f.nodes[i])
                }
            }
        }
        values[0].Write(f.table, f.nodes[0])
        @Expect(semaWriteRejected({ => f.table.ClearRange(0, 2, 2, f.nodes[2..4]) }))
        @Expect(semaWriteRejected({ => f.table.ClearRange(0, 2, 3, [f.nodes[2], f.nodes[3], f.nodes[5]]) }))
        for (i in 2..5) { values[i].Check(f.table, f.nodes[i]) }
        f.table.ClearRange(0, 2, 3, f.nodes[2..5])
        for (i in 2..5) {
            let node = f.nodes[i]
            @Expect(f.table.GetTy(node).isNone())
            @Expect(f.table.TestAttr(node, Attribute.PUBLIC), i % 2 == 0)
            @Expect(f.table.TestAttr(node, Attribute.DOES_NOT_THROW), false)
            @Expect(f.table.GetResolvedMode(node) == ASTMode.NOT)
            for (flag in semaFlags) { @Expect(f.table.GetFlag(node, flag), false) }
            @Expect(f.table.GetDesugarExpr(node).isNone())
            @Expect(f.table.GetTarget(node).isNone())
            @Expect(f.table.GetCallInfo(node).isNone())
            @Expect(f.table.GetNameRefInfo(node).isNone())
            @Expect(f.table.GetConstNumValue(node).isNone())
            @Expect(f.table.GetMapExpr(node).isNone())
            @Expect(f.table.GetSymbolTarget(node).isNone())
        }
        for (i in 5..8) { values[i].Check(f.table, f.nodes[i]) }
        values[0].Check(f.table, f.nodes[0])
        try (retry = f.table.BeginSlotWrite(0)) { values[2].Write(f.table, f.nodes[2]) }
        values[2].Check(f.table, f.nodes[2])
    }

    @TestCase
    func syntheticRowsGrowAlongsideParsedAndSerialRows(): Unit {
        let f = SemaFixture(1, 1)
        let parsed = SemaPayload(0)
        try (guard = f.table.BeginSlotWrite(0)) { parsed.Write(f.table, f.nodes[2]) }
        let serial = SemaPayload(0)
        serial.Write(f.table, f.nodes[0])
        let nodes = Array<Node>(80, { _ => RefExpr() })
        let values = Array<SemaPayload>(nodes.size, { i => SemaPayload(i) })
        for (i in 0..nodes.size) {
            let node = nodes[i]
            node.EnableAttr(Attribute.PUBLIC)
            @Assert(node.astIdentity, 0u64)
            let id = f.table.AllocSyntheticId(node)
            @Assert(Int64(id.raw), f.table.nodeCount + i)
            @Assert(f.ctx.GetNodeId(node).raw, id.raw)
            @Expect(f.table.TestAttr(node, Attribute.PUBLIC))
            @Expect(f.table.GetTy(node).isNone())
            values[i].Write(f.table, node)
        }
        @Expect(semaWriteRejected({ => let _ = f.table.AllocSyntheticId(nodes[0]) }))
        try (guard = f.table.BeginSlotWrite(0)) {
            @Expect(semaWriteRejected({ => f.table.SetTarget(nodes[0], None) }))
        }
        for (i in 0..nodes.size) { values[i].Check(f.table, nodes[i]) }
        f.table.SetTarget(nodes[0], None)
        @Expect(f.table.GetTarget(nodes[0]).isNone())
        parsed.Check(f.table, f.nodes[2])
        serial.Check(f.table, f.nodes[0])
    }

    @TestCase
    func packedFlagsAreIndependent(): Unit {
        let f = SemaFixture(0, 1)
        let node = f.nodes[0]
        for (i in 0..semaFlags.size) {
            f.table.SetFlag(node, semaFlags[i], true)
            for (j in 0..semaFlags.size) { @Expect(f.table.GetFlag(node, semaFlags[j]), i == j) }
            f.table.SetFlag(node, semaFlags[i], false)
        }
        for (flag in semaFlags) { f.table.SetFlag(node, flag, true) }
        for (i in 0..semaFlags.size) {
            f.table.SetFlag(node, semaFlags[i], false)
            for (j in 0..semaFlags.size) { @Expect(f.table.GetFlag(node, semaFlags[j]), i != j) }
            f.table.SetFlag(node, semaFlags[i], true)
        }
    }

    @TestCase
    func detachMaterializesAllBucketsFlagsAndSyntheticNodes(): Unit {
        let pkg = Package("detachAll")
        let file = File()
        let varDecl = VarDecl()
        let refExpr = RefExpr()
        let memberAccess = MemberAccess()
        let callExpr = CallExpr()
        let subscriptExpr = SubscriptExpr()
        let refType = RefType()
        let qualType = QualifiedType()
        let varPattern = VarPattern()
        let typePattern = TypePattern()
        let matchExpr = MatchExpr()
        let matchCase = MatchCase()
        matchCase.patterns.add(varPattern)
        matchCase.patterns.add(typePattern)
        matchExpr.matchCases.add(matchCase)
        let block = Block()
        block.body.add(refExpr)
        block.body.add(memberAccess)
        block.body.add(callExpr)
        block.body.add(subscriptExpr)
        block.body.add(matchExpr)
        varDecl.initializer = Some(block)
        varDecl.typeNode = Some(refType)
        let decl2 = VarDecl()
        decl2.typeNode = Some(qualType)
        file.decls.add(varDecl)
        file.decls.add(decl2)
        pkg.files.add(file)

        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let start = Int64(varDecl.nodeId.raw)
        let slots = Array<Int32>(nodes.size, { i => if (i < start) { -1i32 } else { 0i32 } })
        let table = ctx.AttachPackageSemaTable(nodes, slots, 1)

        let intTy = PrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = PrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let aliasTyVal = PrimitiveTy(TypeKind.TYPE_UINT32)
        let callee = FuncDecl()
        let targetDecl = VarDecl()
        let aliasTargetDecl = TypeAliasDecl()
        let desugar1 = RefExpr()
        let desugar2 = RefExpr()
        let desugar3 = RefExpr()
        let mappedExpr = RefExpr()
        let initReplacement = RefExpr()
        let symRef = Symbol("symRef", node: refExpr)
        let symBoundTarget = VarDecl()

        table.RunBodyWorkers({ =>
            let worker = spawn {
                try (guard = table.BeginSlotWrite(0)) {
                    refExpr.SetTy(intTy)
                    refExpr.EnableAttr(Attribute.DOES_NOT_THROW)
                    refExpr.resolvedMode = ASTMode.FULL
                    refExpr.isConst = true
                    refExpr.isBaseFunc = true
                    refExpr.isInFlowExpr = true
                    refExpr.isAlone = false
                    refExpr.compilerAddedTyArgs = true
                    refExpr.isThis = true
                    refExpr.isSuper = true
                    refExpr.desugarExpr = Some(desugar1)
                    refExpr.mapExpr = Some(mappedExpr)
                    refExpr.ref.target = Some(targetDecl)
                    refExpr.symbol = Some(symRef)
                    symRef.target = Some(symBoundTarget)
                    refExpr.callOrPattern = Some(callExpr)
                    refExpr.matchedParentTy = Some(boolTy)
                    refExpr.aliasTarget = Some(aliasTargetDecl)
                    refExpr.instantiationTypes.add(intTy)
                    refExpr.constNumValue.asInt = IntLiteral(123i64, TypeKind.TYPE_INT64, false)

                    memberAccess.target = Some(callee)
                    memberAccess.isExposedAccess = true
                    memberAccess.isPattern = true

                    callExpr.resolvedFunction = Some(callee)
                    callExpr.callKind = CallKind.CALL_DECLARED_FUNCTION

                    subscriptExpr.isTupleAccess = true

                    refType.ref.target = Some(targetDecl)
                    refType.aliasTy = Some(aliasTyVal)
                    qualType.target = Some(callee)

                    varPattern.desugarExpr = Some(desugar2)
                    typePattern.desugarExpr = Some(desugar3)
                    typePattern.needRuntimeTypeCheck = false
                    typePattern.matchBeforeRuntime = false

                    varDecl.initializer = Some(initReplacement)
                }
            }
            worker.get()
        })

        // Also allocate a synthetic node while attached and populate it.
        let synthetic = RefExpr()
        ctx.AssignNodeId(synthetic)
        synthetic.SetTy(boolTy)
        synthetic.EnableAttr(Attribute.PUBLIC)
        synthetic.ref.target = Some(callee)
        synthetic.isThis = true
        @Assert(synthetic.semaStorage.isSome())

        ctx.DetachPackageSemaTable(nodes)

        @Expect(ctx.GetSemaTable().isNone())
        @Expect(pkg.semaTable.isNone())
        for (node in nodes) { @Expect(node.semaStorage.isNone()) }
        @Expect(synthetic.semaStorage.isNone())

        // Verify ALL dense, flag, sparse, symbol-binding, and synthetic fields survived detach.
        @Expect(refEq(refExpr.GetTy().getOrThrow(), intTy))
        @Expect(refExpr.TestAttr(Attribute.DOES_NOT_THROW))
        @Expect(refExpr.resolvedMode == ASTMode.FULL)
        @Expect(refExpr.isConst && refExpr.isBaseFunc && refExpr.isInFlowExpr)
        @Expect(!refExpr.isAlone && refExpr.compilerAddedTyArgs && refExpr.isThis && refExpr.isSuper)
        @Expect(refEq(refExpr.desugarExpr.getOrThrow(), desugar1))
        @Expect(refEq(refExpr.mapExpr.getOrThrow(), mappedExpr))
        @Expect(refEq(refExpr.ref.target.getOrThrow(), targetDecl))
        @Expect(refEq(refExpr.symbol.getOrThrow(), symRef))
        @Expect(refEq(symRef.target.getOrThrow(), symBoundTarget))
        @Expect(refEq(refExpr.callOrPattern.getOrThrow(), callExpr))
        @Expect(refEq(refExpr.matchedParentTy.getOrThrow(), boolTy))
        @Expect(refEq(refExpr.aliasTarget.getOrThrow(), aliasTargetDecl))
        @Expect(refEq(refExpr.GetInstantiationTypesOrNone().getOrThrow()[0], intTy))
        @Expect(refExpr.GetConstNumValue().getOrThrow().asInt.`Int64`(), 123)

        @Expect(refEq(memberAccess.target.getOrThrow(), callee))
        @Expect(memberAccess.isExposedAccess && memberAccess.isPattern)
        @Expect(refEq(callExpr.resolvedFunction.getOrThrow(), callee))
        @Expect(callExpr.callKind == CallKind.CALL_DECLARED_FUNCTION)
        @Expect(subscriptExpr.isTupleAccess)
        @Expect(refEq(refType.ref.target.getOrThrow(), targetDecl))
        @Expect(refEq(refType.aliasTy.getOrThrow(), aliasTyVal))
        @Expect(refEq(qualType.target.getOrThrow(), callee))
        @Expect(refEq(varPattern.desugarExpr.getOrThrow(), desugar2))
        @Expect(refEq(typePattern.desugarExpr.getOrThrow(), desugar3))
        @Expect(!typePattern.needRuntimeTypeCheck && !typePattern.matchBeforeRuntime)
        @Expect(refEq(varDecl.initializer.getOrThrow(), initReplacement))

        @Expect(refEq(synthetic.GetTy().getOrThrow(), boolTy))
        @Expect(synthetic.TestAttr(Attribute.PUBLIC))
        @Expect(refEq(synthetic.ref.target.getOrThrow(), callee))
        @Expect(synthetic.isThis)

        // Post-detach reads and mutations work directly on AST fields across threads.
        let r1 = spawn { (callExpr.constNumValue, memberAccess.instantiationTypes) }
        let r2 = spawn { (callExpr.constNumValue, memberAccess.instantiationTypes) }
        let (c1, i1) = r1.get()
        let (c2, i2) = r2.get()
        @Expect(refEq(c1, c2) && refEq(i1, i2))
        refExpr.SetTy(boolTy)
        @Expect(refEq(refExpr.GetTy().getOrThrow(), boolTy))
    }

    @TestCase
    func semaLazyValueLockFreeReadsAndConcurrentSingleCreate(): Unit {
        let lock = Mutex()
        let lazy = SemaLazyValue<ConstNumValue>(None, lock)
        @Expect(lazy.Get().isNone())
        let start = Barrier(8)
        let tasks = Array<Future<ConstNumValue>>(8, { _ =>
            spawn {
                start.wait()
                lazy.GetOrCreate({ => ConstNumValue() })
            }
        })
        let first = tasks[0].get()
        for (i in 1..tasks.size) {
            @Expect(refEq(first, tasks[i].get()))
        }
        @Expect(refEq(lazy.Get().getOrThrow(), first))
    }

    @TestCase
    func detachFlushesOnlyCurrentOwnerSymbolBindingDeterministically(): Unit {
        let pkg = Package("detachOwner")
        let file = File()
        let firstOwner = RefExpr()
        let secondOwner = RefExpr()
        let oldTarget = VarDecl()
        let newTarget = VarDecl()
        let decl1 = VarDecl()
        let decl2 = VarDecl()
        decl1.initializer = Some(firstOwner)
        decl2.initializer = Some(secondOwner)
        file.decls.add(decl1)
        file.decls.add(decl2)
        pkg.files.add(file)

        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let nodes = ctx.GetPackageSemaNodes(pkg)
        let slots = Array<Int32>(nodes.size, repeat: PackageSemaTable.SERIAL_SLOT)
        let _ = ctx.AttachPackageSemaTable(nodes, slots, 0)

        let sym = Symbol("rebound", node: firstOwner)
        firstOwner.symbol = Some(sym)
        sym.target = Some(oldTarget)
        // Reassign symbol ownership to secondOwner and bind a different target.
        sym.node = Some(secondOwner)
        secondOwner.symbol = Some(sym)
        sym.target = Some(newTarget)

        ctx.DetachPackageSemaTable(nodes)
        @Expect(refEq(sym.target.getOrThrow(), newTarget))
    }
}
