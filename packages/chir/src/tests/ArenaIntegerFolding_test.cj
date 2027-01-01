package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{OptBodyFixture, OptPackageFixture}
import cjcj::chir.bchir.{BCHIR, BCHIRDefinition, BCHIRInterpreter, BCHIRIsWideIntegerOp, BCHIRLinker, IResult,
    IValUtils, InterpreterValueKind, NormalizeIntegerForKind}
import cjcj::chir.opt.{ArenaConstEval, ArenaOptLiteral, ArenaOptRef, ArenaSmallOpts}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::option.{ArchType, GlobalOptions}
import cjcj::utils.OverflowStrategy
import cjcj::utils.OverflowStrategyIndex
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaIntegerFoldingTest {
    @TestCase
    func multiBranchFoldingNormalizesNegativeInt8SelectorWidth(): Unit {
        let f = OptPackageFixture()
        let pass = ArenaSmallOpts(f.pkg)
        for ((kind, selectorBits, caseBits) in [
            (TypeKind.TYPE_INT8, UInt64.Max, 0xffu64), (TypeKind.TYPE_UINT8, 0xffu64, UInt64.Max),
            (TypeKind.TYPE_INT16, UInt64.Max, 0xffffu64), (TypeKind.TYPE_UINT16, 0xffffu64, UInt64.Max),
            (TypeKind.TYPE_INT32, UInt64.Max, 0xffffffffu64), (TypeKind.TYPE_UINT32, 0xffffffffu64, UInt64.Max),
            (TypeKind.TYPE_INT64, UInt64.Max, UInt64.Max), (TypeKind.TYPE_UINT64, UInt64.Max, UInt64.Max)
        ]) {
            let fn = f.Fn("switch" + TypeKindIndex(kind).toString())
            let fallback = fn.Block()
            let matched = fn.Block()
            let selector = ArenaOptLiteral(fn.body, f.Ty(kind), LiteralKind.INT, bits: selectorBits)
            fn.body.AppendExpr(fn.entry, ExprKind.MULTIBRANCH, [selector, fn.Target(fallback), fn.Target(matched)],
                payload: [1u64, caseBits])
            fn.Exit(fallback)
            fn.Exit(matched)
            fn.Verify()
            @Assert(pass.RunRemoveUnreachableBlocks() > 0)
            fn.Verify()
            let jump = fn.body.ReadBlock(fn.entry).lastExpr
            @Expect(ArenaExprKind(fn.body.ReadExpr(jump).kind) == ExprKind.GOTO)
            @Expect(fn.body.Operand(jump, 0), fn.Target(matched))
            @Expect(fn.body.ReadBlock(fallback).group, ARENA_INVALID_ID)
        }
    }

    @TestCase
    func multiBranchFoldingMatchesUIntNativeAt32Bits(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_UINT_NATIVE, 32, true)
    }

    @TestCase
    func multiBranchFoldingUsesDefaultForUIntNativeAt64Bits(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_UINT_NATIVE, 64, false)
    }

    @TestCase
    func multiBranchFoldingUsesTargetWidthForIntNative(): Unit {
        CheckNativeSwitchFolding(TypeKind.TYPE_INT_NATIVE, 32, true)
        CheckNativeSwitchFolding(TypeKind.TYPE_INT_NATIVE, 64, false)
    }

    private func CheckNativeSwitchFolding(kind: TypeKind, pointerBits: UInt64, matches: Bool): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("nativeSwitch")
        let fallback = fn.Block()
        let matched = fn.Block()
        let selector = ArenaOptLiteral(fn.body, f.Ty(kind), LiteralKind.INT, bits: 0xffffffffu64)
        fn.body.AppendExpr(fn.entry, ExprKind.MULTIBRANCH, [selector, fn.Target(fallback), fn.Target(matched)],
            payload: [1u64, UInt64.Max])
        fn.Exit(fallback)
        fn.Exit(matched)
        fn.Verify()
        @Assert(ArenaSmallOpts(f.pkg).RunRemoveUnreachableBlocks(pointerBits: pointerBits) > 0)
        fn.Verify()
        let jump = fn.body.ReadBlock(fn.entry).lastExpr
        @Assert(ArenaExprKind(fn.body.ReadExpr(jump).kind) == ExprKind.GOTO)
        @Expect(fn.body.Operand(jump, 0), fn.Target(if (matches) { matched } else { fallback }))
        @Expect(fn.body.ReadBlock(if (matches) { fallback } else { matched }).group, ARENA_INVALID_ID)
    }

    @TestCase
    func constEvalSkipsEmptyPackageOnlyWhenDependencyOutputIsDiscarded(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("empty")
        fn.Exit(fn.entry)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let discarded = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([]), skipWhenEmpty: true)
        @Expect(discarded.isEmpty())
        let dependencies = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, dependencies, initFuncs: Some([]))
        @Expect(dependencies.size, 1)
    }

    @TestCase
    func constEvalEmptyExplicitScheduleWithConstGlobalPreservesDependencyMode(): Unit {
        let f = OptPackageFixture()
        let initializer = f.Fn("initValue", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
        let value = ArenaOptLiteral(initializer.body, f.int, LiteralKind.INT, bits: 17)
        let global = StoreConstEvalGlobal(f, initializer, "value", value)
        f.pkg.initFuncsForConstVar.add(initializer.id)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let pass = ArenaConstEval(diag)
        let discarded = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([]), skipWhenEmpty: true)
        @Assert(discarded.isEmpty())
        @Expect(f.types.ReadGlobal(global).initializerKind, 2u8)
        let dependencies = ArrayList<BCHIR>()
        pass.RunOnPackage(f.pkg, dependencies, initFuncs: Some([]))
        @Assert(dependencies.size, 1)
        @Expect(!dependencies[0].GetGlobalVars().isEmpty())
        @Expect(f.types.ReadGlobal(global).initializerKind, 2u8)
        pass.RunOnPackage(f.pkg, discarded, initFuncs: Some([initializer.id]), skipWhenEmpty: true)
        let row = f.types.ReadGlobal(global)
        @Assert(row.initializerKind, 1u8)
        @Expect(f.types.ReadConstant(row.initializer).bits, 17u64)
    }

    @TestCase
    func constEvalNativeMultiBranchMatchesAt32Bits(): Unit {
        CheckConstEvalNativeSwitch(true, 11)
    }

    @TestCase
    func constEvalNativeMultiBranchUsesDefaultAt64Bits(): Unit {
        CheckConstEvalNativeSwitch(false, 22)
    }

    @TestCase
    func constEvalUsesTargetOptionsForNativeSwitches(): Unit {
        for (arch in [ArchType.WASM32, ArchType.ARM32, ArchType.X86_64]) {
            let options = GlobalOptions()
            options.target.arch = arch
            CheckConstEvalNativeSwitch(options.target.Is32BitPointer(), if (arch == ArchType.X86_64) { 22u64 } else { 11u64 },
                options: Some(options))
        }
    }

    private func CheckConstEvalNativeSwitch(is32BitPointer: Bool, expected: UInt64,
        options!: Option<GlobalOptions> = None): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for (kind in [TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_INT_NATIVE]) {
            // Exercise truncation on the case key and on the selector independently.
            for ((selectorBits, caseBits) in [(0xffffffffu64, UInt64.Max), (UInt64.Max, 0xffffffffu64)]) {
                let f = OptPackageFixture()
                let native = f.Ty(kind)
                let select = f.Fn("select", params: [native], ret: f.int, attrs: OptTestAttr(Attribute.CONST))
                let fallback = select.Block()
                let matched = select.Block()
                let slot = select.Value(ArenaOptRef(f.types, f.int))
                select.body.SetGroupParameters(select.group, select.params, returnValue: slot)
                select.body.AppendExpr(select.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
                select.body.AppendExpr(select.entry, ExprKind.MULTIBRANCH,
                    [select.params[0], select.Target(fallback), select.Target(matched)], payload: [1u64, caseBits])
                for ((block, bits) in [(matched, 11u64), (fallback, 22u64)]) {
                    let value = ArenaOptLiteral(select.body, f.int, LiteralKind.INT, bits: bits)
                    select.body.AppendExpr(block, ExprKind.STORE, [value, slot])
                    select.Exit(block)
                }
                select.Verify()

                let initializer = f.Fn("initResult", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let input = ArenaOptLiteral(initializer.body, native, LiteralKind.INT, bits: selectorBits)
                let result = initializer.Value(f.int)
                initializer.Apply(initializer.entry, select.id, args: [input], result: result)
                let global = StoreConstEvalGlobal(f, initializer, "result", result)
                let pass = if (let Some(opts) <- options) {
                    ArenaConstEval(diag, opts: opts)
                } else { ArenaConstEval(diag, is32BitPointer: is32BitPointer) }
                pass.RunOnPackage(f.pkg, ArrayList<BCHIR>(),
                    initFuncs: Some([initializer.id]), skipWhenEmpty: true)
                let row = f.types.ReadGlobal(global)
                @Assert(row.initializerKind, 1u8)
                @Expect(f.types.ReadConstant(row.initializer).bits, expected)
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func constEvalSchedulesNativeMultiBranchInitializerAtTargetWidth(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for (is32BitPointer in [true, false]) {
            let f = OptPackageFixture()
            let root = f.Fn("packageInit")
            let fallback = root.Block()
            let matched = root.Block()
            f.types.SetPackageInitFuncIds(root.id, ARENA_INVALID_ID)
            let selector = ArenaOptLiteral(root.body, f.Ty(TypeKind.TYPE_UINT_NATIVE), LiteralKind.INT,
                bits: 0xffffffffu64)
            root.body.AppendExpr(root.entry, ExprKind.MULTIBRANCH, [selector, root.Target(fallback), root.Target(matched)],
                payload: [1u64, UInt64.Max])
            for ((block, name, bits) in [(matched, "matched", 11u64), (fallback, "fallback", 22u64)]) {
                let initializer = f.Fn(name + "Init", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let value = ArenaOptLiteral(initializer.body, f.int, LiteralKind.INT, bits: bits)
                StoreConstEvalGlobal(f, initializer, name, value)
                root.Apply(block, initializer.id)
                root.Exit(block)
            }
            root.Verify()
            ArenaConstEval(diag, is32BitPointer: is32BitPointer).RunOnPackage(f.pkg, ArrayList<BCHIR>(),
                skipWhenEmpty: true)
            @Expect(f.types.ReadGlobal(f.pkg.globals[0]).initializerKind, if (is32BitPointer) { 1u8 } else { 2u8 })
            @Expect(f.types.ReadGlobal(f.pkg.globals[1]).initializerKind, if (is32BitPointer) { 2u8 } else { 1u8 })
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func constEvalNativeMultiBranchKeepsFirstNormalizedKey(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let cases = [2u64, 0xffffffffu64, UInt64.Max]
        for ((is32BitPointer, selectorBits, expected) in [(true, 0xffffffffu64, 11u64), (false, UInt64.Max, 22u64)]) {
            let f = OptPackageFixture()
            let native = f.Ty(TypeKind.TYPE_UINT_NATIVE)
            let select = f.Fn("select", params: [native], ret: f.int, attrs: OptTestAttr(Attribute.CONST))
            let fallback = select.Block()
            let first = select.Block()
            let second = select.Block()
            let slot = select.Value(ArenaOptRef(f.types, f.int))
            select.body.SetGroupParameters(select.group, select.params, returnValue: slot)
            select.body.AppendExpr(select.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.int)])
            select.body.AppendExpr(select.entry, ExprKind.MULTIBRANCH,
                [select.params[0], select.Target(fallback), select.Target(first), select.Target(second)], payload: cases)
            for ((block, bits) in [(fallback, 33u64), (first, 11u64), (second, 22u64)]) {
                let value = ArenaOptLiteral(select.body, f.int, LiteralKind.INT, bits: bits)
                select.body.AppendExpr(block, ExprKind.STORE, [value, slot])
                select.Exit(block)
            }
            select.Verify()

            let root = f.Fn("packageInit")
            let defaultInit = root.Block()
            let firstInit = root.Block()
            let secondInit = root.Block()
            f.types.SetPackageInitFuncIds(root.id, ARENA_INVALID_ID)
            let selector = ArenaOptLiteral(root.body, native, LiteralKind.INT, bits: selectorBits)
            root.body.AppendExpr(root.entry, ExprKind.MULTIBRANCH,
                [selector, root.Target(defaultInit), root.Target(firstInit), root.Target(secondInit)], payload: cases)
            for ((block, name) in [(defaultInit, "fallback"), (firstInit, "first"), (secondInit, "second")]) {
                let initializer = f.Fn(name + "Init", attrs: OptTestAttr(Attribute.CONST), kind: FuncKind.GLOBALVAR_INIT)
                let input = ArenaOptLiteral(initializer.body, native, LiteralKind.INT, bits: selectorBits)
                let result = initializer.Value(f.int)
                initializer.Apply(initializer.entry, select.id, args: [input], result: result)
                StoreConstEvalGlobal(f, initializer, name, result)
                root.Apply(block, initializer.id)
                root.Exit(block)
            }
            root.Verify()

            // Scheduling chooses which global is initialized. The bytecode chooses its value.
            ArenaConstEval(diag, is32BitPointer: is32BitPointer).RunOnPackage(f.pkg, ArrayList<BCHIR>())
            let selected = if (is32BitPointer) { 1 } else { 2 }
            for (i in 0..f.pkg.globals.size) {
                let row = f.types.ReadGlobal(f.pkg.globals[i])
                if (i == selected) {
                    @Assert(row.initializerKind, 1u8)
                    @Expect(f.types.ReadConstant(row.initializer).bits, expected)
                } else {
                    @Expect(row.initializerKind, 2u8)
                }
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func interpreterNativeIntegersUseTargetWidth(): Unit {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        let signed = 0xffffffffi64
        let unsigned = BCHIRCellFromUInt64(UInt64.Max)
        for (is32BitPointer in [true, false]) {
            let expectedSigned = if (is32BitPointer) { -1i64 } else { signed }
            let expectedUnsigned = if (is32BitPointer) { 0xffffffffu64 } else { UInt64.Max }
            @Expect(NormalizeIntegerForKind(InterpreterValueKind.IINTNAT, signed, is32BitPointer: is32BitPointer),
                expectedSigned)
            @Expect(BCHIRUInt64FromCell(NormalizeIntegerForKind(InterpreterValueKind.IUINTNAT, unsigned,
                is32BitPointer: is32BitPointer)), expectedUnsigned)
            @Expect(IValUtils.PrimitiveIntNat(signed, is32BitPointer: is32BitPointer).GetInt(), expectedSigned)
            @Expect(BCHIRUInt64FromCell(IValUtils.PrimitiveUIntNat(unsigned, is32BitPointer: is32BitPointer).GetInt()),
                expectedUnsigned)
            for ((op, raw, expected) in [(OpCode.INTNAT, signed, expectedSigned),
                (OpCode.UINTNAT, unsigned, BCHIRCellFromUInt64(expectedUnsigned))]) {
                let bchir = BCHIR()
                let code = bchir.GetLinkedByteCode()
                code.PushOp(op)
                code.Push8Bytes(raw)
                code.PushOp(OpCode.EXIT)
                let result = BCHIRInterpreter(bchir, diag, is32BitPointer: is32BitPointer).Run()
                if (let ISuccess(value) <- result) {
                    @Expect(value.GetInt(), expected)
                } else {
                    @Assert(false)
                }
                let initializer = BCHIRDefinition()
                initializer.PushOp(op)
                initializer.Push8Bytes(raw)
                bchir.AddGlobalVar("native", initializer)
                let linker = BCHIRLinker(is32BitPointer: is32BitPointer)
                let globals = linker.RunForConstEval(ArrayList<BCHIR>([bchir]))
                @Expect(globals[linker.GetGVARId("native")].GetInt(), expected)
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    @TestCase
    func interpreterNativeArithmeticUsesTargetWidth(): Unit {
        let nativeSigned = TypeKindIndex(TypeKind.TYPE_INT_NATIVE)
        let nativeUnsigned = TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
        let throwing = OverflowStrategyIndex(OverflowStrategy.THROWING)
        let plain = OverflowStrategyIndex(OverflowStrategy.NA)
        for ((literal, kind, raw, is32BitPointer, overflow) in [
            (OpCode.INTNAT, nativeSigned, -2147483648i64, true, true),
            (OpCode.INTNAT, nativeSigned, -2147483648i64, false, false),
            (OpCode.INT8, TypeKindIndex(TypeKind.TYPE_INT8), Int64(Int8.Min), false, true),
            (OpCode.INT16, TypeKindIndex(TypeKind.TYPE_INT16), Int64(Int16.Min), false, true),
            (OpCode.INT32, TypeKindIndex(TypeKind.TYPE_INT32), Int64(Int32.Min), false, true),
            (OpCode.INT64, TypeKindIndex(TypeKind.TYPE_INT64), Int64.Min, false, true),
            (OpCode.INTNAT, nativeSigned, Int64.Min, false, true),
            (OpCode.UINTNAT, nativeUnsigned, 0i64, false, false),
            (OpCode.UINTNAT, nativeUnsigned, -1i64, false, true)
        ]) {
            for (op in [OpCode.UN_NEG_EXC, OpCode.UN_NEG]) {
                let diag = BasicDiagnosticEngine()
                diag.SetSourceManager(BasicSourceManager())
                diag.DisableDiagnose()
                let args = if (op == OpCode.UN_NEG_EXC) { [kind, throwing, 0] } else { [kind, throwing] }
                let result = try {
                    RunIntegerOp([(literal, raw)], op, args, diag, is32BitPointer: is32BitPointer)
                } catch (_: OverflowException) {
                    INotRun
                }
                match (result) {
                    case ISuccess(value) =>
                        @Expect(overflow, false)
                        if (!overflow) { @Expect(value.GetInt(), -raw) }
                    case IException(_) => @Expect(overflow, true)
                    case _ => @Expect(false)
                }
                let diagnostics = diag.GetStoredDiags()
                @Expect(diagnostics.size, if (overflow) { 1 } else { 0 })
                for (error in diagnostics) {
                    @Expect(error.subDiags.size, 1)
                    for (note in error.subDiags) { @Expect(note.subDiagMessage, "OverflowException") }
                }
            }
        }

        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        for ((literal, kind) in [(OpCode.UINTNAT, TypeKind.TYPE_UINT_NATIVE), (OpCode.UINT64, TypeKind.TYPE_UINT64)]) {
            let typeCell = TypeKindIndex(kind)
            let max = (literal, BCHIRCellFromUInt64(UInt64.Max))
            let shift = RunIntegerOp([max, (OpCode.INT64, 1)], OpCode.BIN_RSHIFT,
                [typeCell, plain, TypeKindIndex(TypeKind.TYPE_INT64)], diag)
            if (let ISuccess(value) <- shift) { @Expect(value.GetInt(), 0x7fff_ffff_ffff_ffffi64) }
            else { @Expect(false) }
            let greater = RunIntegerOp([max, (literal, 0)], OpCode.BIN_GT, [typeCell, plain], diag)
            if (let ISuccess(value) <- greater) { @Expect(value.GetBool(), true) }
            else { @Expect(false) }
            for (floatKind in [TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64]) {
                let cast = RunIntegerOp([(literal, Int64.Min)], OpCode.TYPECAST,
                    [typeCell, TypeKindIndex(floatKind), plain], diag)
                if (let ISuccess(value) <- cast) { @Expect(value.GetFloat(), 9223372036854775808.0) }
                else { @Expect(false) }
            }
        }
        @Expect(diag.GetErrorCount(), 0)
    }

    private func RunIntegerOp(operands: Array<(OpCode, Int64)>, op: OpCode, args: Array<Int64>,
        diag: BasicDiagnosticEngine, is32BitPointer!: Bool = false): IResult {
        let bchir = BCHIR()
        let code = bchir.GetLinkedByteCode()
        for ((literal, raw) in operands) {
            code.PushOp(literal)
            if (BCHIRIsWideIntegerOp(literal)) { code.Push8Bytes(raw) }
            else { code.PushCell(raw) }
        }
        code.PushOp(op)
        for (arg in args) { code.PushCell(arg) }
        code.PushOp(OpCode.EXIT)
        return BCHIRInterpreter(bchir, diag, is32BitPointer: is32BitPointer).Run()
    }

    private func StoreConstEvalGlobal(f: OptPackageFixture, initializer: OptBodyFixture, name: String,
        value: ValId): GlobalId {
        var row = GlobalSlot()
        row.name = f.types.strings.Intern(name)
        row.sourceName = row.name
        row.packageName = f.types.strings.Intern(f.pkg.name)
        row.typeId = ArenaOptRef(f.types, f.int)
        row.attrBits = OptTestAttr(Attribute.CONST)
        row.initializerKind = 2
        row.initializer = initializer.id
        let global = f.types.AddGlobal(row)
        f.pkg.globals.add(global)
        let target = initializer.body.CreateValue(ARENA_GLOBAL, row.typeId, meta: global)
        initializer.body.AppendExpr(initializer.entry, ExprKind.STORE, [value, target])
        initializer.Exit(initializer.entry)
        initializer.Verify()
        return global
    }

    @TestCase
    func interpreterUnaryHonorsOverflowStrategyAndBitNotAtInt64Min(): Unit {
        let sat = OverflowStrategyIndex(OverflowStrategy.SATURATING)
        let wrap = OverflowStrategyIndex(OverflowStrategy.WRAPPING)
        let plain = OverflowStrategyIndex(OverflowStrategy.NA)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())

        // Saturating signed negation of Int8.Min -> 127 (not wrapped -128)
        let sat8 = RunIntegerOp([(OpCode.INT8, Int64(Int8.Min))], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT8), sat], diag)
        if (let ISuccess(v) <- sat8) { @Expect(v.GetInt(), 127i64) } else { @Expect(false) }

        // Saturating unsigned negation of UInt8(1) -> 0 (not wrapped 255)
        let satU8 = RunIntegerOp([(OpCode.UINT8, 1i64)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_UINT8), sat], diag)
        if (let ISuccess(v) <- satU8) { @Expect(v.GetInt(), 0i64) } else { @Expect(false) }

        // Saturating unsigned negation of UInt64(1) -> 0 (not UInt64.Max)
        let satU64 = RunIntegerOp([(OpCode.UINT64, 1i64)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_UINT64), sat], diag)
        if (let ISuccess(v) <- satU64) { @Expect(v.GetInt(), 0i64) } else { @Expect(false) }

        // Saturating signed negation of Int64.Min -> Int64.Max (must not throw host OverflowException)
        let sat64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT64), sat], diag)
        if (let ISuccess(v) <- sat64) { @Expect(v.GetInt(), Int64.Max) } else { @Expect(false) }

        // Wrapping signed negation of Int64.Min -> Int64.Min (must not throw host OverflowException)
        let wrap64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_NEG,
            [TypeKindIndex(TypeKind.TYPE_INT64), wrap], diag)
        if (let ISuccess(v) <- wrap64) { @Expect(v.GetInt(), Int64.Min) } else { @Expect(false) }

        // Bitwise NOT of Int64.Min -> Int64.Max (must not throw host OverflowException)
        let not64 = RunIntegerOp([(OpCode.INT64, Int64.Min)], OpCode.UN_BITNOT,
            [TypeKindIndex(TypeKind.TYPE_INT64), plain], diag)
        if (let ISuccess(v) <- not64) { @Expect(v.GetInt(), Int64.Max) } else { @Expect(false) }

        @Expect(diag.GetErrorCount(), 0)
    }
}
