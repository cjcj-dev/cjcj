package cjcj::ast

import std.collection.ArrayList
import std.sync.Barrier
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
        for (fork in [f.ctx.ForkForBodyOverlay(), f.ctx.ForkForBody()]) {
            @Expect(semaWriteRejected({ => let _ = PackageSemaTable(fork, f.nodes, slots, 0) }))
        }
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
}
