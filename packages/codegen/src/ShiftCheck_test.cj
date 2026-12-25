package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{DebugLocation, ExprKind, Position}
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private func ShiftLocation(): DebugLocation {
    return DebugLocation("/fixture/shift.cj", 1u32, Position(1u32, 3u32), Position(1u32, 20u32),
        scopeInfo: ArrayList<Int64>([0, 1]))
}

// The textual body of a function shifting lhsType by a parameter or a literal.
private func ShiftBody(kind: ExprKind, strategy: OverflowStrategy, lhsType: (ArenaCGDeclarations) -> ArenaTypeRef,
    countType: (ArenaCGDeclarations) -> ArenaTypeRef, literal!: ?UInt64 = None): String {
    let c = CGFixture("shift_check_test")
    let left = lhsType(c)
    let right = countType(c)
    let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([left, right]), c.GetUnitTy()), "shiftFixture",
        srcCodeIdentifier: "shiftFixture", packageName: "shift_check_test")
    fn.SetDebugLocation(ShiftLocation())
    let value = fn.Param(left, ShiftLocation())
    let param = fn.Param(right, ShiftLocation())
    let group = CGGroup(fn)
    group.Block()
    let entry = group.Entry()
    let count = if (let Some(bits) <- literal) { entry.Constant(right, bits) } else { param }
    entry.Binary(kind, left, value, count, overflowStrategy: strategy)
    entry.Exit()

    let arena = FrozenPackage(c.pkg)
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    let context = TestCodeGenContext(arena, options, false, DiagnosticEngine())
    let part = SubCHIRPackage(1)
    part.AddFunction(fn)
    let mod = CGModule(part, context)
    try {
        EmitFunctionIR(mod, fn)
        mod.FinalizeDebugInfo()
        let llvm = mod.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(llvm)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        for (piece in llvm.PrintToString().split("\ndefine ")) {
            if (piece.split("\n")[0].contains("@shiftFixture(")) {
                var body = piece.split("\n}")[0]
                // Spell out the message a throwing helper is named after.
                for ((symbol, message) in mod.GetCGContext().GetCJStringsRef()) { body = body.replace(symbol, message) }
                return body
            }
        }
        throw IllegalStateException("shiftFixture was not emitted")
    } finally {
        mod.Clear()
    }
}

private func Count(text: String, needle: String): Int64 { text.split(needle).size - 1 }

private func Block(body: String, label: String): String { body.split("\n${label}:")[1].split("\n\n")[0] }

// NA is lowered by GenerateBitwiseOperation, THROWING by the overflow dispatcher.
private func Strategies(): Array<OverflowStrategy> { [OverflowStrategy.NA, OverflowStrategy.THROWING] }

@Test
public class ShiftCheckTest {
    @TestCase
    public func variableCountHasOneHotComparison(): Unit {
        for (strategy in Strategies()) {
            for (kind in [ExprKind.LSHIFT, ExprKind.RSHIFT]) {
                let body = ShiftBody(kind, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() })
                @Expect(Count(body, "icmp uge i64"), 1)
                @Expect(Count(body, "icmp slt i64"), 1)
                @Expect(Count(body, "icmp "), 2)
                // The sign only selects the message, after the range check failed.
                let hot = body.split("br i1")[0]
                @Expect(hot.contains(", 64"))
                @Expect(!hot.contains("icmp slt"))
                @Expect(Count(body, "CreateArithmeticException_msg.cold."), 2)
                @Expect(body.contains("label %shift.negative, label %shift.too.large"))
                @Expect(Block(body, "shift.negative").contains("Overshift: Negative shift count!"))
                @Expect(Block(body, "shift.too.large").contains("Overshift: Value of right operand is greater"))
            }
        }
    }

    @TestCase
    public func narrowCountsCompareInTheirOwnWidth(): Unit {
        for (strategy in Strategies()) {
            let signed = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt8Ty() })
            @Expect(Count(signed, "icmp uge i8"), 1)
            @Expect(Count(signed, "icmp slt i8"), 1)
            let unsigned = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUInt32Ty() }, { c => c.GetUInt8Ty() })
            @Expect(Count(unsigned, "icmp uge i8"), 1)
            @Expect(unsigned.split("br i1")[0].contains(", 32"))
            let wide = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() })
            // The count is checked before it is truncated to the shifted type.
            @Expect(Count(wide, "icmp uge i64"), 1)
            @Expect(wide.split("br i1")[0].contains(", 8"))
            @Expect(!wide.split("br i1")[0].contains("trunc"))
        }
    }

    @TestCase
    public func inRangeConstantCountHasNoCheck(): Unit {
        for (strategy in Strategies()) {
            for (count in [0u64, 1u64, 63u64]) {
                let body = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                    literal: count)
                @Expect(Count(body, "icmp "), 0)
                @Expect(Count(body, "br i1"), 0)
                @Expect(!body.contains("CreateArithmeticException_msg.cold."))
            }
            let narrow = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUInt8Ty() }, { c => c.GetInt64Ty() },
                literal: 7u64)
            @Expect(narrow.contains("lshr i8"))
            @Expect(!narrow.contains("CreateArithmeticException_msg.cold."))
        }
    }

    @TestCase
    public func outOfRangeConstantCountStillThrows(): Unit {
        for (strategy in Strategies()) {
            // Constant guards fold: both branches are taken for a negative count,
            // only the range check for a non-negative one.
            for ((count, taken) in [(64u64, 1), (65u64, 1), (UInt64(Int64.Max), 1), (UInt64.Max, 2), (1u64 << 63, 2)]) {
                let body = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                    literal: count)
                @Expect(Count(body, "CreateArithmeticException_msg.cold."), 2)
                @Expect(Count(body, "br i1 true"), taken)
            }
            // The bound is the width of the shifted value, not of the count.
            let narrow = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() },
                literal: 8u64)
            @Expect(Count(narrow, "CreateArithmeticException_msg.cold."), 2)
            // An unsigned count with its top bit set keeps the negative message.
            let unsigned = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetUInt8Ty() },
                literal: 200u64)
            @Expect(Count(unsigned, "br i1 true"), 2)
        }
    }
}
