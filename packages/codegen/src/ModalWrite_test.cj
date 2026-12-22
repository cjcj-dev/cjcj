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
        // This write takes the checked barrier under either owner; HeapHopPlainField tells the two owners apart.
        heap.AddField("payload", c.GetRefTy(c.WithModal(payloadTy, ModalInfo(CHIRMode.MAYBE))))
        holder.AddField("heap", c.GetRefTy(heapTy), demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64, 0u64], ModalWriteKind.MAYBE_LOCAL)
    }

    @TestCase
    func HeapHopPlainField(): Unit {
        let (holder, holderTy) = Class("Holder")
        let (heap, heapTy) = Class("Heap")
        let (_, payloadTy) = Class("Payload")
        heap.AddField("payload", c.GetRefTy(payloadTy))
        holder.AddField("heap", c.GetRefTy(heapTy), demode: true)
        Check(c.WithModal(holderTy, ModalInfo(CHIRMode.MUST)), [0u64, 0u64], ModalWriteKind.ORDINARY)
    }

    @TestCase
    func HeapOwnerModalFieldUsesMaybeLocalBarrier(): Unit {
        for (mode in [CHIRMode.MAYBE, CHIRMode.MUST]) {
            let (holder, holderTy) = Class("Holder")
            let (_, payloadTy) = Class("Payload")
            holder.AddField("payload", c.GetRefTy(c.WithModal(payloadTy, ModalInfo(mode))))
            Check(holderTy, [0u64], ModalWriteKind.MAYBE_LOCAL)
        }
    }

    // Every row of the official decision table, plus the region-storage exception.
    @TestCase
    func DecisionTableMatchesOfficial(): Unit {
        for (owner in [0u8, 1u8, 2u8]) {
            for (member in [0u8, 1u8, 2u8]) {
                for (inlineGeneric in [false, true]) {
                    let regional = owner != 0
                    func select(copyable: Bool, demode: Bool): String {
                        KindName(SelectModalWrite(owner, member, copyable: copyable, demode: demode,
                            inlineGeneric: inlineGeneric, regionStorageOnly: false))
                    }
                    @Expect(select(true, false), if (regional) { "maybe-local" } else { "ordinary" })
                    @Expect(select(true, true), if (regional) { "maybe-local" } else { "ordinary" })
                    @Expect(select(false, true), if (regional) { "demode" } else { "ordinary" })
                    let proven = member == 0 || (owner == 2 && member == 2 && !inlineGeneric)
                    @Expect(select(false, false), if (proven) { "ordinary" } else { "maybe-local" })
                }
            }
        }
        @Expect(KindName(SelectModalWrite(2, 0, copyable: false, demode: false, inlineGeneric: false,
            regionStorageOnly: true)), "demode")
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
