package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, DebugLocation, ExprKind, Position}
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

private func ShiftLocation(): DebugLocation {
    return DebugLocation("/fixture/shift.cj", 1u32, Position(1u32, 3u32), Position(1u32, 20u32),
        scopeInfo: ArrayList<Int64>([0, 1]))
}

private func TargetOptions(arch: ArchType): GlobalOptions {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = arch
    options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
    return options
}

private func ExtractFixtureBody(mod: CGModule, fixtureName: String): String {
    let llvm = mod.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(llvm)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    for (piece in llvm.PrintToString().split("\ndefine ")) {
        if (piece.split("\n")[0].contains("@${fixtureName}(")) {
            var body = piece.split("\n}")[0]
            // Spell out the message a throwing helper is named after.
            for ((symbol, message) in mod.GetCGContext().GetCJStringsRef()) { body = body.replace(symbol, message) }
            return body
        }
    }
    throw IllegalStateException("${fixtureName} was not emitted")
}

// The textual body of a function shifting lhsType by a parameter or a literal
// via BinaryExprDispatcher -> GenerateBitwiseOperation -> GenerateOverShiftCheck.
private func ShiftBody(kind: ExprKind, strategy: OverflowStrategy, lhsType: (ArenaCGDeclarations) -> ArenaTypeRef,
    countType: (ArenaCGDeclarations) -> ArenaTypeRef, literal!: ?UInt64 = None,
    arch!: ArchType = ArchType.X86_64): String {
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
    let context = TestCodeGenContext(arena, TargetOptions(arch), false, DiagnosticEngine())
    let part = SubCHIRPackage(1)
    part.AddFunction(fn)
    let mod = CGModule(part, context)
    try {
        EmitFunctionIR(mod, fn)
        mod.FinalizeDebugInfo()
        return ExtractFixtureBody(mod, "shiftFixture")
    } finally {
        mod.Clear()
    }
}

// Exercises TRY_LSHIFT / TRY_RSHIFT through TerminatorExprDispatcher ->
// HandleWithExceptionTerminator -> HandleBinaryExpression -> GenerateBitwiseOperation,
// with a real unwind landing pad and a normal continuation block consuming the shifted value.
private func TryShiftBody(kind: ExprKind, strategy: OverflowStrategy, lhsType: (ArenaCGDeclarations) -> ArenaTypeRef,
    countType: (ArenaCGDeclarations) -> ArenaTypeRef, literal!: ?UInt64 = None,
    neverOverflow!: Bool = false): String {
    let c = CGFixture("try_shift_check_test")
    let left = lhsType(c)
    let right = countType(c)
    let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([left, right]), c.GetUnitTy()), "tryShiftFixture",
        srcCodeIdentifier: "tryShiftFixture", packageName: "try_shift_check_test")
    fn.SetDebugLocation(ShiftLocation())
    let value = fn.Param(left, ShiftLocation())
    let param = fn.Param(right, ShiftLocation())
    let group = CGGroup(fn)
    group.Block()
    let entry = group.Entry()
    let success = group.Block()
    let unwind = group.Block()
    unwind.LandingPad()
    let count = if (let Some(bits) <- literal) { entry.Constant(right, bits) } else { param }
    let shifted = entry.TryBinary(left, kind, value, count, success, unwind)
    shifted.SetOverflowStrategy(strategy)
    if (neverOverflow) { shifted.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
    let _ = success.Binary(ExprKind.ADD, left, shifted, value, overflowStrategy: OverflowStrategy.WRAPPING)
    success.Exit()
    unwind.Exit()

    let arena = FrozenPackage(c.pkg)
    let context = TestCodeGenContext(arena, TargetOptions(ArchType.X86_64), false, DiagnosticEngine())
    let part = SubCHIRPackage(1)
    part.AddFunction(fn)
    let mod = CGModule(part, context)
    try {
        EmitFunctionIR(mod, fn)
        mod.FinalizeDebugInfo()
        return ExtractFixtureBody(mod, "tryShiftFixture")
    } finally {
        mod.Clear()
    }
}

// Exercises the second shift emission entry:
// OverflowDispatcher.GenerateOverflowBinary -> GenerateThrowingBinaryIntOp -> GenerateCheckedShift.
private func OverflowShiftBody(kind: ExprKind, lhsType: (ArenaCGDeclarations) -> ArenaTypeRef,
    countType: (ArenaCGDeclarations) -> ArenaTypeRef, literal!: ?UInt64 = None,
    arch!: ArchType = ArchType.X86_64): String {
    let c = CGFixture("overflow_shift_check_test")
    let left = lhsType(c)
    let right = countType(c)
    let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([left, right]), c.GetUnitTy()),
        "overflowShiftFixture", srcCodeIdentifier: "overflowShiftFixture", packageName: "overflow_shift_check_test")
    fn.SetDebugLocation(ShiftLocation())
    let _ = fn.Param(left, ShiftLocation())
    let _ = fn.Param(right, ShiftLocation())
    let group = CGGroup(fn)
    group.Block()
    group.Entry().Exit()

    let arena = FrozenPackage(c.pkg)
    let context = TestCodeGenContext(arena, TargetOptions(arch), false, DiagnosticEngine())
    let part = SubCHIRPackage(1)
    part.AddFunction(fn)
    let mod = CGModule(part, context)
    try {
        let cgFn = mod.GetOrInsertCGFunction(fn)
        let rawFn = cgFn.GetRawFunction()
        let chirBody = arena.GetBody(fn.id).getOrThrow()
        let decls = ArenaCGDeclarations(arena)
        let state = ArenaEmitState(chirBody, decls.FunctionReference(chirBody.FunctionId()), decls)
        let lhsVal = state.ParameterAt(0)
        let rhsVal = state.ParameterAt(1)
        let lhsCGType = mod.GetArenaCGType(left)
        let rhsCGType = mod.GetArenaCGType(right)
        let lhsRaw = cgFn.GetArgByIndexFromCHIR(0)
        let rhsRaw = if (let Some(bits) <- literal) {
            unsafe { LLVMConstInt(rhsCGType.GetLLVMType(), bits, 0) }
        } else {
            cgFn.GetArgByIndexFromCHIR(1)
        }
        mod.SetOrUpdateMappedCGValue(lhsVal, CGValue(lhsRaw, lhsCGType))
        mod.SetOrUpdateMappedCGValue(rhsVal, CGValue(rhsRaw, rhsCGType))
        try (irBuilder = IRBuilder2(mod)) {
            irBuilder.SetInsertCGFunction(cgFn)
            let entryBB = irBuilder.CreateEntryBasicBlock(rawFn, "entry")
            irBuilder.SetInsertPoint(entryBB)
            let _ = GenerateOverflowBinary(irBuilder, OverflowStrategy.THROWING, kind, lhsVal, rhsVal, Some(left))
            irBuilder.CreateRetVoid()
        }
        return ExtractFixtureBody(mod, "overflowShiftFixture")
    } finally {
        mod.Clear()
    }
}

private func Count(text: String, needle: String): Int64 { text.split(needle).size - 1 }

private func ParseBlocks(body: String): (String, HashMap<String, String>) {
    let blocks = HashMap<String, String>()
    var entryLabel = ""
    var currentLabel = ""
    var currentText = ""
    let lines = body.split("\n")
    for (i in 1..lines.size) {
        let line = lines[i]
        if (line.isEmpty()) { continue }
        if (!line.startsWith(" ") && !line.startsWith("\t") && !line.startsWith(";") && line.contains(":")) {
            if (!currentLabel.isEmpty()) {
                blocks[currentLabel] = currentText
            }
            currentLabel = line.split(":")[0].trimAscii()
            if (entryLabel.isEmpty()) { entryLabel = currentLabel }
            currentText = line
        } else if (!currentLabel.isEmpty()) {
            currentText += "\n" + line
        }
    }
    if (!currentLabel.isEmpty()) {
        blocks[currentLabel] = currentText
    }
    return (entryLabel, blocks)
}

private func TerminatorLine(block: String): String {
    let lines = block.split("\n")
    var i = lines.size - 1
    while (i >= 0) {
        let trimmed = lines[i].trimAscii()
        if (!trimmed.isEmpty()) { return trimmed }
        i -= 1
    }
    return ""
}

private func CleanLabelToken(raw: String): String {
    raw.split("\n")[0].split(",")[0].trimAscii().split(" ")[0].trimAscii()
}

private func InvokeUnwindTarget(block: String): Option<String> {
    let parts = block.split("unwind label %")
    if (parts.size >= 2) {
        return Some(CleanLabelToken(parts[1]))
    }
    return None
}

private func NextUnconditionalTarget(block: String): Option<String> {
    let term = TerminatorLine(block)
    if (term.startsWith("br label %")) {
        return Some(CleanLabelToken(term.split("br label %")[1]))
    }
    return None
}

// Follows unconditional and constant-folded conditional branches from the entry block.
private func FollowConstantBranches(body: String): (String, String) {
    let (entryLabel, blocks) = ParseBlocks(body)
    var current = entryLabel
    for (_ in 0..16) {
        let block = blocks[current]
        if (let Some(next) <- NextUnconditionalTarget(block)) {
            current = next
            continue
        }
        let term = TerminatorLine(block)
        if (term.startsWith("br i1 true, label %")) {
            let parts = term.split("label %")
            if (parts.size >= 3) {
                current = CleanLabelToken(parts[1])
                continue
            }
        } else if (term.startsWith("br i1 false, label %")) {
            let parts = term.split("label %")
            if (parts.size >= 3) {
                current = CleanLabelToken(parts[2])
                continue
            }
        }
        return (current, block)
    }
    return (current, blocks[current])
}

private func GuardBlock(body: String): (String, String) {
    let (entryLabel, blocks) = ParseBlocks(body)
    var current = entryLabel
    for (_ in 0..8) {
        let block = blocks[current]
        if (let Some(next) <- NextUnconditionalTarget(block)) {
            current = next
            continue
        }
        return (current, block)
    }
    return (current, blocks[current])
}

private func AssertVariableShiftGuard(body: String, countWidth: String, shiftWidth: Int64, shiftOp: String,
    signedCount!: Bool = true): Unit {
    @Expect(Count(body, "icmp uge ${countWidth}"), 1)
    let checks: Int64 = if (signedCount) { 2 } else { 1 }
    @Expect(Count(body, "icmp "), checks)
    @Expect(Count(body, "CreateArithmeticException_msg.cold."), checks)

    let (_, guardBlock) = GuardBlock(body)
    @Expect(guardBlock.contains("%shift.range.check = icmp uge ${countWidth}"))
    @Expect(guardBlock.contains(", ${shiftWidth}"))
    @Expect(!guardBlock.contains("icmp slt"))
    @Expect(!guardBlock.contains("CreateArithmeticException_msg.cold."))
    @Expect(!guardBlock.contains("${shiftOp} "))
    let (_, blocks) = ParseBlocks(body)
    if (signedCount) {
        @Expect(TerminatorLine(guardBlock).startsWith("br i1 %shift.range.check, label %shift.overshift, label %shift.ok"))
        let overshift = blocks["shift.overshift"]
        @Expect(overshift.contains("%shift.negative.check = icmp slt ${countWidth}"))
        @Expect(overshift.contains(", 0"))
        @Expect(TerminatorLine(overshift).startsWith("br i1 %shift.negative.check, label %shift.negative, label %shift.too.large"))

        let neg = blocks["shift.negative"]
        @Expect(neg.contains("CreateArithmeticException_msg.cold."))
        @Expect(neg.contains("Overshift: Negative shift count!"))
        @Expect(neg.contains("unreachable"))
        @Expect(!neg.contains("Overshift: Value of right operand is greater"))
    } else {
        @Expect(TerminatorLine(guardBlock).startsWith("br i1 %shift.range.check, label %shift.too.large, label %shift.ok"))
        @Expect(!body.contains("shift.negative"))
        @Expect(!body.contains("icmp slt"))
    }

    let tooLarge = blocks["shift.too.large"]
    @Expect(tooLarge.contains("CreateArithmeticException_msg.cold."))
    @Expect(tooLarge.contains("Overshift: Value of right operand is greater"))
    @Expect(tooLarge.contains("unreachable"))
    @Expect(!tooLarge.contains("Overshift: Negative shift count!"))

    let ok = blocks["shift.ok"]
    @Expect(ok.contains("${shiftOp} "))
    @Expect(!ok.contains("CreateArithmeticException_msg.cold."))
}

private func AssertInRangeConstantNoGuard(body: String, expectedShift: String): Unit {
    @Expect(Count(body, "icmp "), 0)
    @Expect(Count(body, "br i1"), 0)
    @Expect(!body.contains("CreateArithmeticException_msg.cold."))
    @Expect(body.contains(expectedShift))
}

private func AssertConstantShiftReaches(body: String, expectedLabel: String, expectedMessage: String,
    signedCount!: Bool = true): Unit {
    let helpers: Int64 = if (signedCount) { 2 } else { 1 }
    @Expect(Count(body, "CreateArithmeticException_msg.cold."), helpers)
    let (_, guardBlock) = GuardBlock(body)
    let errorLabel = if (signedCount) { "shift.overshift" } else { "shift.too.large" }
    @Expect(TerminatorLine(guardBlock).startsWith("br i1 true, label %${errorLabel}, label %shift.ok"))
    let (reachedLabel, reachedBlock) = FollowConstantBranches(body)
    @Expect(reachedLabel, expectedLabel)
    @Expect(reachedBlock.contains("CreateArithmeticException_msg.cold."))
    @Expect(reachedBlock.contains(expectedMessage))
    @Expect(reachedBlock.contains("unreachable"))
}

// BinaryExprDispatcher excludes LSHIFT/RSHIFT from ShouldUseOverflowBinary, so
// every OverflowStrategy on a binary shift lowers through GenerateBitwiseOperation
// -> GenerateOverShiftCheck -> EmitShiftCountGuard.
private func BinaryShiftStrategies(): Array<OverflowStrategy> {
    [
        OverflowStrategy.NA,
        OverflowStrategy.THROWING,
        OverflowStrategy.WRAPPING,
        OverflowStrategy.SATURATING,
        OverflowStrategy.CHECKED
    ]
}

@Test
public class ShiftCheckTest {
    @TestCase
    public func variableCountHasOneHotComparison(): Unit {
        for (strategy in BinaryShiftStrategies()) {
            let lshift = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() })
            AssertVariableShiftGuard(lshift, "i64", 64, "shl")
            let ashr = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() })
            AssertVariableShiftGuard(ashr, "i64", 64, "ashr")
            let lshr = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUInt64Ty() }, { c => c.GetInt64Ty() })
            AssertVariableShiftGuard(lshr, "i64", 64, "lshr")
        }
    }

    @TestCase
    public func narrowCountsCompareInTheirOwnWidth(): Unit {
        for (strategy in BinaryShiftStrategies()) {
            let signed = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt8Ty() })
            AssertVariableShiftGuard(signed, "i8", 64, "shl")
            let unsigned = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUInt32Ty() }, { c => c.GetUInt8Ty() })
            AssertVariableShiftGuard(unsigned, "i8", 32, "lshr", signedCount: false)
            let wide = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() })
            // The count is checked before it is truncated to the shifted type.
            AssertVariableShiftGuard(wide, "i64", 8, "shl")
            let (_, guardBlock) = GuardBlock(wide)
            @Expect(!guardBlock.contains("trunc"))
        }
    }

    @TestCase
    public func inRangeConstantCountHasNoCheck(): Unit {
        for (strategy in BinaryShiftStrategies()) {
            for (count in [0u64, 1u64, 63u64]) {
                let body = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                    literal: count)
                AssertInRangeConstantNoGuard(body, "shl i64")
            }
            let narrow = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUInt8Ty() }, { c => c.GetInt64Ty() },
                literal: 7u64)
            AssertInRangeConstantNoGuard(narrow, "lshr i8")
        }
    }

    @TestCase
    public func outOfRangeConstantCountStillThrows(): Unit {
        for (strategy in BinaryShiftStrategies()) {
            for (count in [64u64, 65u64, UInt64(Int64.Max)]) {
                let body = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                    literal: count)
                AssertConstantShiftReaches(body, "shift.too.large", "Overshift: Value of right operand is greater")
            }
            for (count in [UInt64.Max, 1u64 << 63]) {
                let body = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                    literal: count)
                AssertConstantShiftReaches(body, "shift.negative", "Overshift: Negative shift count!")
            }
            // The bound is the width of the shifted value, not of the count.
            let narrow = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() },
                literal: 8u64)
            AssertConstantShiftReaches(narrow, "shift.too.large", "Overshift: Value of right operand is greater")
            for (count in [32u64, 127u64, 128u64, 200u64, 255u64]) {
                let unsigned = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetUInt32Ty() }, { c => c.GetUInt8Ty() },
                    literal: count)
                AssertConstantShiftReaches(unsigned, "shift.too.large",
                    "Overshift: Value of right operand is greater", signedCount: false)
            }
        }
    }

    @TestCase
    public func nativeTypesFollowTargetPointerWidth(): Unit {
        // Wasm32: IntNative and UIntNative are 32-bit (valid range 0..31).
        for (strategy in BinaryShiftStrategies()) {
            let wasmSignedVar = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetIntNativeTy() },
                { c => c.GetIntNativeTy() }, arch: ArchType.WASM32)
            AssertVariableShiftGuard(wasmSignedVar, "i32", 32, "ashr")
            let wasmUnsignedVar = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUIntNativeTy() },
                { c => c.GetUIntNativeTy() }, arch: ArchType.WASM32)
            AssertVariableShiftGuard(wasmUnsignedVar, "i32", 32, "lshr", signedCount: false)

            for (count in [0u64, 31u64]) {
                let okSigned = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetIntNativeTy() },
                    { c => c.GetIntNativeTy() }, literal: count, arch: ArchType.WASM32)
                AssertInRangeConstantNoGuard(okSigned, "shl i32")
                let okUnsigned = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUIntNativeTy() },
                    { c => c.GetUIntNativeTy() }, literal: count, arch: ArchType.WASM32)
                AssertInRangeConstantNoGuard(okUnsigned, "lshr i32")
            }

            let wasmAt32 = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetIntNativeTy() },
                { c => c.GetIntNativeTy() }, literal: 32u64, arch: ArchType.WASM32)
            AssertConstantShiftReaches(wasmAt32, "shift.too.large", "Overshift: Value of right operand is greater")
            let wasmUnsignedAt32 = ShiftBody(ExprKind.RSHIFT, strategy, { c => c.GetUIntNativeTy() },
                { c => c.GetUIntNativeTy() }, literal: 32u64, arch: ArchType.WASM32)
            AssertConstantShiftReaches(wasmUnsignedAt32, "shift.too.large",
                "Overshift: Value of right operand is greater", signedCount: false)
            for (negCount in [0xffffffffu64, 1u64 << 31]) {
                let wasmNeg = ShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetIntNativeTy() },
                    { c => c.GetIntNativeTy() }, literal: negCount, arch: ArchType.WASM32)
                AssertConstantShiftReaches(wasmNeg, "shift.negative", "Overshift: Negative shift count!")
            }
        }

        // X86_64: IntNative and UIntNative are 64-bit (32 and 63 in range, 64 throws).
        let x64Var = ShiftBody(ExprKind.LSHIFT, OverflowStrategy.NA, { c => c.GetIntNativeTy() },
            { c => c.GetIntNativeTy() }, arch: ArchType.X86_64)
        AssertVariableShiftGuard(x64Var, "i64", 64, "shl")
        for (count in [32u64, 63u64]) {
            let x64Ok = ShiftBody(ExprKind.LSHIFT, OverflowStrategy.NA, { c => c.GetIntNativeTy() },
                { c => c.GetIntNativeTy() }, literal: count, arch: ArchType.X86_64)
            AssertInRangeConstantNoGuard(x64Ok, "shl i64")
        }
        let x64At64 = ShiftBody(ExprKind.LSHIFT, OverflowStrategy.NA, { c => c.GetUIntNativeTy() },
            { c => c.GetUIntNativeTy() }, literal: 64u64, arch: ArchType.X86_64)
        AssertConstantShiftReaches(x64At64, "shift.too.large", "Overshift: Value of right operand is greater", signedCount: false)
    }

    @TestCase
    public func overflowDispatcherCheckedShiftEntry(): Unit {
        // Variable counts on the second shift emission entry (GenerateCheckedShift).
        AssertVariableShiftGuard(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() }), "i64", 64, "shl")
        AssertVariableShiftGuard(
            OverflowShiftBody(ExprKind.RSHIFT, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() }), "i64", 64, "ashr")
        AssertVariableShiftGuard(
            OverflowShiftBody(ExprKind.RSHIFT, { c => c.GetUInt32Ty() }, { c => c.GetUInt8Ty() }), "i8", 32, "lshr", signedCount: false)
        let wide = OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() })
        AssertVariableShiftGuard(wide, "i64", 8, "shl")
        let (_, wideGuard) = GuardBlock(wide)
        @Expect(!wideGuard.contains("trunc"))
        AssertVariableShiftGuard(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetIntNativeTy() }, { c => c.GetIntNativeTy() },
                arch: ArchType.WASM32), "i32", 32, "shl")

        // In-range constants emit no guard.
        for (count in [0u64, 1u64, 63u64]) {
            AssertInRangeConstantNoGuard(
                OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() }, literal: count),
                "shl i64")
        }
        AssertInRangeConstantNoGuard(
            OverflowShiftBody(ExprKind.RSHIFT, { c => c.GetUInt8Ty() }, { c => c.GetInt64Ty() }, literal: 7u64),
            "lshr i8")
        AssertInRangeConstantNoGuard(
            OverflowShiftBody(ExprKind.RSHIFT, { c => c.GetUIntNativeTy() }, { c => c.GetUIntNativeTy() },
                literal: 31u64, arch: ArchType.WASM32), "lshr i32")

        // Out-of-range constants reach the exact exception block and message.
        AssertConstantShiftReaches(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() }, literal: 64u64),
            "shift.too.large", "Overshift: Value of right operand is greater")
        for (negCount in [UInt64.Max, 1u64 << 63]) {
            AssertConstantShiftReaches(
                OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() }, literal: negCount),
                "shift.negative", "Overshift: Negative shift count!")
        }
        AssertConstantShiftReaches(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt8Ty() }, { c => c.GetInt64Ty() }, literal: 8u64),
            "shift.too.large", "Overshift: Value of right operand is greater")
        AssertConstantShiftReaches(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetInt64Ty() }, { c => c.GetUInt8Ty() }, literal: 200u64),
            "shift.too.large", "Overshift: Value of right operand is greater", signedCount: false)
        AssertConstantShiftReaches(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetIntNativeTy() }, { c => c.GetIntNativeTy() },
                literal: 32u64, arch: ArchType.WASM32), "shift.too.large",
            "Overshift: Value of right operand is greater")
        AssertConstantShiftReaches(
            OverflowShiftBody(ExprKind.LSHIFT, { c => c.GetIntNativeTy() }, { c => c.GetIntNativeTy() },
                literal: 0xffffffffu64, arch: ArchType.WASM32), "shift.negative", "Overshift: Negative shift count!")
    }

    @TestCase
    public func allFixedWidthIntegerTypesRespectExactWidthBounds(): Unit {
        let specs: Array<((ArenaCGDeclarations) -> ArenaTypeRef, String, Int64, Bool)> = [
            ({ c => c.GetInt8Ty() }, "i8", 8, true),
            ({ c => c.GetUInt8Ty() }, "i8", 8, false),
            ({ c => c.GetInt16Ty() }, "i16", 16, true),
            ({ c => c.GetUInt16Ty() }, "i16", 16, false),
            ({ c => c.GetInt32Ty() }, "i32", 32, true),
            ({ c => c.GetUInt32Ty() }, "i32", 32, false),
            ({ c => c.GetInt64Ty() }, "i64", 64, true),
            ({ c => c.GetUInt64Ty() }, "i64", 64, false)
        ]
        for ((tyGetter, irTy, width, isSigned) in specs) {
            let rshiftOp = if (isSigned) { "ashr" } else { "lshr" }
            let varL = ShiftBody(ExprKind.LSHIFT, OverflowStrategy.NA, tyGetter, tyGetter)
            AssertVariableShiftGuard(varL, irTy, width, "shl", signedCount: isSigned)
            let varR = ShiftBody(ExprKind.RSHIFT, OverflowStrategy.THROWING, tyGetter, tyGetter)
            AssertVariableShiftGuard(varR, irTy, width, rshiftOp, signedCount: isSigned)

            let maxOk = UInt64(width - 1)
            AssertInRangeConstantNoGuard(
                ShiftBody(ExprKind.LSHIFT, OverflowStrategy.WRAPPING, tyGetter, tyGetter, literal: 0u64),
                "shl ${irTy}")
            AssertInRangeConstantNoGuard(
                ShiftBody(ExprKind.RSHIFT, OverflowStrategy.SATURATING, tyGetter, tyGetter, literal: maxOk),
                "${rshiftOp} ${irTy}")

            let firstBad = UInt64(width)
            AssertConstantShiftReaches(
                ShiftBody(ExprKind.LSHIFT, OverflowStrategy.NA, tyGetter, tyGetter, literal: firstBad),
                "shift.too.large", "Overshift: Value of right operand is greater", signedCount: isSigned)
            let topBit = 1u64 << UInt64(width - 1)
            AssertConstantShiftReaches(
                ShiftBody(ExprKind.RSHIFT, OverflowStrategy.CHECKED, tyGetter, tyGetter, literal: topBit),
                if (isSigned) { "shift.negative" } else { "shift.too.large" },
                if (isSigned) { "Overshift: Negative shift count!" } else { "Overshift: Value of right operand is greater" },
                signedCount: isSigned)
        }
    }

    @TestCase
    public func tryShiftUnwindsToLandingPadAndContinuesOnValid(): Unit {
        for (strategy in BinaryShiftStrategies()) {
            let body = TryShiftBody(ExprKind.LSHIFT, strategy, { c => c.GetInt64Ty() }, { c => c.GetInt64Ty() },
                neverOverflow: strategy == OverflowStrategy.THROWING)
            let (_, guardBlock) = GuardBlock(body)
            @Expect(TerminatorLine(guardBlock).startsWith("br i1 %shift.range.check, label %shift.overshift, label %shift.ok"))

            let (_, blocks) = ParseBlocks(body)
            let overshift = blocks["shift.overshift"]
            @Expect(TerminatorLine(overshift).startsWith("br i1 %shift.negative.check, label %shift.negative, label %shift.too.large"))

            let neg = blocks["shift.negative"]
            @Expect(neg.contains("invoke void"))
            @Expect(neg.contains("CreateArithmeticException_msg.cold."))
            @Expect(neg.contains("Overshift: Negative shift count!"))
            let negUnwind = InvokeUnwindTarget(neg).getOrThrow()
            @Expect(blocks[negUnwind].contains("landingpad "))

            let tooLarge = blocks["shift.too.large"]
            @Expect(tooLarge.contains("invoke void"))
            @Expect(tooLarge.contains("CreateArithmeticException_msg.cold."))
            @Expect(tooLarge.contains("Overshift: Value of right operand is greater"))
            let tooLargeUnwind = InvokeUnwindTarget(tooLarge).getOrThrow()
            @Expect(tooLargeUnwind, negUnwind)
            @Expect(blocks[tooLargeUnwind].contains("landingpad "))

            let ok = blocks["shift.ok"]
            @Expect(ok.contains("shl i64"))
            @Expect(!ok.contains("CreateArithmeticException_msg.cold."))
            let normalCont = NextUnconditionalTarget(ok).getOrThrow()
            @Expect(normalCont != negUnwind)
            @Expect(!blocks[normalCont].contains("landingpad "))
            @Expect(blocks[normalCont].contains("add i64"))
        }

        // In-range literal inside try block emits no guard or invoke, flowing straight to normal continuation.
        let tryInRange = TryShiftBody(ExprKind.RSHIFT, OverflowStrategy.THROWING, { c => c.GetUInt64Ty() },
            { c => c.GetInt64Ty() }, literal: 3u64, neverOverflow: true)
        AssertInRangeConstantNoGuard(tryInRange, "lshr i64")
        let (_, tryInRangeReached) = FollowConstantBranches(tryInRange)
        @Expect(tryInRangeReached.contains("add i64"))
        @Expect(!tryInRangeReached.contains("landingpad "))

        // Out-of-range literals inside try block reach the exact invoke block and unwind to landingpad.
        let tryTooLarge = TryShiftBody(ExprKind.LSHIFT, OverflowStrategy.THROWING, { c => c.GetInt64Ty() },
            { c => c.GetInt64Ty() }, literal: 64u64)
        let (_, tryTooLargeBlocks) = ParseBlocks(tryTooLarge)
        let (tooLargeLabel, tooLargeBlock) = FollowConstantBranches(tryTooLarge)
        @Expect(tooLargeLabel, "shift.too.large")
        @Expect(tooLargeBlock.contains("invoke void"))
        @Expect(tooLargeBlock.contains("Overshift: Value of right operand is greater"))
        @Expect(tryTooLargeBlocks[InvokeUnwindTarget(tooLargeBlock).getOrThrow()].contains("landingpad "))

        let tryNeg = TryShiftBody(ExprKind.LSHIFT, OverflowStrategy.THROWING, { c => c.GetInt64Ty() },
            { c => c.GetInt64Ty() }, literal: UInt64.Max)
        let (_, tryNegBlocks) = ParseBlocks(tryNeg)
        let (negLabel, negBlock) = FollowConstantBranches(tryNeg)
        @Expect(negLabel, "shift.negative")
        @Expect(negBlock.contains("invoke void"))
        @Expect(negBlock.contains("Overshift: Negative shift count!"))
        @Expect(tryNegBlocks[InvokeUnwindTarget(negBlock).getOrThrow()].contains("landingpad "))
    }
}
