package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRMode, INVALID_LOCATION, ModalInfo}
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ModalWriteTest {
    private let c = CGFixture("modal_write_test")

    private func Class(name: String): (ArenaDefinition, ArenaTypeRef) {
        let def = c.CreateClassDef("modal_write_test", name)
        let ty = c.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        c.pkg.definitions.add(def.id)
        return (def, ty)
    }

    private func Check(owner: ArenaTypeRef, path: Array<UInt64>, expected: ModalWriteKind): Unit {
        let receiver = c.GetRefTy(owner)
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([receiver]), c.GetUnitTy()), "write")
        fn.Param(receiver, INVALID_LOCATION)
        CGGroup(fn).Block().Exit()
        let pkg = FrozenPackage(c.pkg)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let context = TestCodeGenContext(pkg, options, false, DiagnosticEngine())
        let mod = CGModule(SubCHIRPackage(1), context)
        try (ir = IRBuilder2(mod)) {
            let state = ArenaEmitState(pkg.GetBody(fn.id).getOrThrow(), fn, c)
            let actual = ClassifyMemberWrite(ir, state.ParameterAt(0), ArrayList<UInt64>(path))
            @Expect(KindName(actual), KindName(expected))
        } finally {
            mod.Clear()
            context.Clear()
        }
    }

    private func KindName(kind: ModalWriteKind): String {
        match (kind) {
            case ModalWriteKind.ORDINARY => "ordinary"
            case ModalWriteKind.MAYBE_LOCAL => "maybe-local"
            case ModalWriteKind.DEMODE => "demode"
        }
    }

    @TestCase
    func InlineDemodeStructKeepsRegionalOwner(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (_, heapTy) = Class("Heap")
        let record = c.CreateStructDef("modal_write_test", "Inline")
        let recordTy = c.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        c.pkg.definitions.add(record.id)
        record.AddField("payload", c.GetRefTy(heapTy))
        holder.AddField("record", recordTy, demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64, 0u64], ModalWriteKind.DEMODE)
    }

    @TestCase
    func InlineTupleAndVArrayKeepRegionalOwner(): Unit {
        let (holder, holderTy) = Class("Holder")
        let array = c.GetVArrayTy(c.GetInt64Ty(), 3u64)
        let tuple = c.GetTupleTy(ArrayList<ArenaTypeRef>([c.GetInt64Ty(), array]))
        holder.AddField("tuple", tuple, demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64, 1u64, 2u64], ModalWriteKind.MAYBE_LOCAL)
    }

    @TestCase
    func DemodeReferenceHopMovesToHeapOwner(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (heap, heapTy) = Class("Heap")
        let (_, payloadTy) = Class("Payload")
        // A modal final field exposes whether the classifier uses the pointee's heap mode.
        heap.AddField("payload", c.GetRefTy(c.WithModal(payloadTy, ModalInfo(CHIRMode.MAYBE))))
        holder.AddField("heap", c.GetRefTy(heapTy), demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64, 0u64], ModalWriteKind.ORDINARY)
    }

    @TestCase
    func ProvenLocalToLocalUsesOrdinaryBarrier(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (_, payloadTy) = Class("Payload")
        holder.AddField("payload", c.GetRefTy(payloadTy))
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64], ModalWriteKind.ORDINARY)
    }

    @TestCase
    func HeapDemodeFieldUsesOrdinaryBarrier(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (_, payloadTy) = Class("Payload")
        holder.AddField("payload", c.GetRefTy(payloadTy), demode: true)
        Check(holderTy, [0u64], ModalWriteKind.ORDINARY)
    }

    @TestCase
    func RegionalDemodeFieldUsesDemodeBarrier(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (_, payloadTy) = Class("Payload")
        holder.AddField("payload", c.GetRefTy(payloadTy), demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MAYBE)), [0u64], ModalWriteKind.DEMODE)
    }

    @TestCase
    func CopyableRegionalFieldUsesMaybeLocalBarrier(): Unit {
        let (holder, holderTy) = Class("Holder")
        holder.AddField("payload", c.GetInt64Ty(), demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64], ModalWriteKind.MAYBE_LOCAL)
    }
}
