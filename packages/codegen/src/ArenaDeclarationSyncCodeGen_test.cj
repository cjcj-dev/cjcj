package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_FUNCTION, ARENA_GLOBAL, ARENA_INVALID_ID, ArenaExprKind, ArenaValueTag, Attribute,
    ChirArenaPackage, ChirBodyReader, ExprKind, FuncId, FuncKind, INVALID_LOCATION}
import cjcj::chir.opt.{ArenaCFFIFuncWrapper, ArenaClosureConversion, ArenaSanitizerCoverage}
import cjcj::chir.GV_PKG_INIT_ONCE_FLAG as packageInitFlag
import cjcj::option.{ArchType, GlobalOptions, OutputMode, TripleInfo}
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.env.getVariable
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationSyncCodeGenTest {
    private func AddResetDeclaration(b: ArenaCGDeclarations): Unit {
        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = b.GetClassTy(anyDef, ArrayList<ArenaTypeRef>())
        anyDef.SetType(anyTy)
        let ptr = b.GetCPointerTy(b.GetUnitTy())
        let args = ArrayList<ArenaTypeRef>([b.GetRefTy(anyTy), b.GetCPointerTy(b.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(b.GetFuncTy(args, b.GetInt32Ty()), "reportResetFailureV1",
            srcCodeIdentifier: "reportResetFailureV1", packageName: "std.core")
        report.EnableAttr(Attribute.IMPORTED)
    }

    private func HasIdOnlyCall(body: ChirBodyReader, target: FuncId): Bool {
        let root = body.ReadGroup(body.RootGroup())
        let block = body.ReadBlock(root.entry)
        var expr = block.firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.APPLY) {
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION && body.ReadValue(callee).meta == target &&
                    body.ValueNames(callee)[0] == ARENA_INVALID_ID) { return true }
            }
            expr = body.ReadLink(expr).next
        }
        return false
    }

    @TestCase
    func convertedCallsAndExplicitImportAliasesVerifyInLLVM(): Unit {
        let b = CGFixture("sync")
        let pkg = b.pkg
        let args = ArrayList<ArenaTypeRef>()
        let unit = b.GetUnitTy()
        let intTy = b.GetInt32Ty()
        let signature = b.GetFuncTy(args, unit)
        let raw = b.CreateFunction(b.GetFuncTy(args, intTy, isCFunc: true), "rawExport",
            srcCodeIdentifier: "publicExport", packageName: "sync")
        let rawEntry = CGGroup(raw).Block()
        let slot = rawEntry.Allocate(b.GetRefTy(intTy), intTy)
        let seven = rawEntry.Constant(intTy, 7u64)
        slot.ReturnSlot()
        rawEntry.Store(seven, slot)
        rawEntry.Exit()

        let initFn = b.CreateFunction(b.GetFuncTy(args, b.GetVoidTy()), "_CGP4synciiHv", packageName: "sync")
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
        let entry = CGGroup(initFn).Block()
        let child = CGGroup(initFn, nested: true)
        let lambda = entry.Lambda(child, signature, name: "_CLdirect", source: "direct")
        let block = child.Block()
        block.Exit()
        entry.Apply(unit, lambda)
        let first = b.CreateFunction(signature, "callFirst", rawMangledName: "rawCall", packageName: "dep")
        first.EnableAttr(Attribute.IMPORTED)
        let data = b.CreateGlobalVar(b.GetRefTy(intTy), "dataFirst", rawMangledName: "rawData", packageName: "dep")
        data.EnableAttr(Attribute.IMPORTED)
        let second = b.GlobalReference(data.id, pkg.typeArena.InternString("@dataSecond"), data.row.typeId)
        for ((fn, gv) in [(first, data), (first.Alias("callSecond"), second)]) {
            entry.Apply(unit, fn)
            entry.Load(intTy, entry.Symbol(gv))
        }
        entry.Exit()
        AddResetDeclaration(b)

        ArenaClosureConversion.RunOnPackage(pkg)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        let funcs = ArenaCGDeclarations(pkg).GetGlobalFunctions()
        let lifted = funcs.filter({ fn => fn.GetIdentifier() == "@_CLdirect" })[0]
        let wrapper = funcs.filter({ fn => fn.GetIdentifier() == "@publicExport" })[0]
        @Assert(wrapper.IsCFFIWrapper())
        @Assert(HasIdOnlyCall(pkg.GetBody(initFn.id).getOrThrow(), lifted.id))
        @Assert(HasIdOnlyCall(pkg.GetBody(wrapper.id).getOrThrow(), raw.id))
        let ir = VerifiedIR(pkg, ".declarations.ll")
        for (callee in ["@rawExport(", "@_CLdirect(", "@callFirst(", "@callSecond("]) {
            @Assert(ir.split("\n").any({ line => line.contains("call ") && line.contains(callee) }))
        }
    }

    private func VerifiedIR(arena: ChirArenaPackage, suffix: String): String {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        let diag = DiagnosticEngine()
        let modules = TestGenPackageModules(arena, options, false, diag)
        try {
            @Assert(modules.size, 1)
            let module = modules[0]
            let ir = module.PrintToString()
            let verified = VerifyModule(module)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            if (let Some(opt) <- getVariable("CJCJ_CHIR_NATIVE_TEST_OPT")) {
                let output = getVariable("CJCJ_CHIR_NATIVE_TEST_IR").getOrThrow() + suffix
                @Assert(FileUtil.WriteToFile(output, ir))
                @Assert(execute(opt, ["-passes=verify", "-disable-output", output]), 0)
            }
            return ir
        } finally { ClearPackageModules(modules) }
    }

    private func PackageInit(b: ArenaCGDeclarations): CGBlock {
        let signature = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy())
        let fn = b.CreateFunction(signature, "_CGP4synciiHv", packageName: "sync")
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        b.pkg.typeArena.SetPackageInitFuncIds(fn.id, ARENA_INVALID_ID)
        AddResetDeclaration(b)
        return CGGroup(fn).Block()
    }

    @TestCase
    func sanitizerIdOnlyCounterVerifiesInLLVM(): Unit {
        let b = CGFixture("sync")
        let pkg = b.pkg
        let initBlock = PackageInit(b)
        let flag = b.CreateGlobalVar(b.GetRefTy(b.GetBoolTy()), packageInitFlag,
            srcCodeIdentifier: packageInitFlag, packageName: "sync")
        let yes = initBlock.BoolConstant(true)
        initBlock.Store(yes, initBlock.Symbol(flag))
        initBlock.Exit()
        let probe = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()), "probe", packageName: "sync")
        let block = CGGroup(probe).Block()
        block.Exit()

        let options = GlobalOptions()
        options.sancovOption.inline8bitCounters = true
        @Assert(ArenaSanitizerCoverage(options).RunOnPackage(pkg, DiagnosticEngine()))
        let globals = ArenaCGDeclarations(pkg).GetGlobalVars()
        let id = globals.filter({ gv => gv.GetIdentifier() == "@sancov$_8bit_counters" })[0].id
        let initId = pkg.typeArena.ReadGlobal(id).initializer
        for ((fn, kind, operand) in [(probe.id, ExprKind.LOAD, 0u32),
            (initId, ExprKind.STORE, 1u32)]) {
            let body = pkg.GetBody(fn).getOrThrow()
            var found = false
            for (expr in 0..body.ExprCount() where ArenaExprKind(body.ReadExpr(expr).kind) == kind) {
                let value = body.Operand(expr, operand)
                if (ArenaValueTag(value) == ARENA_GLOBAL && body.ReadValue(value).meta == id) {
                    @Assert(body.ValueNames(value)[0], ARENA_INVALID_ID)
                    found = true
                }
            }
            @Assert(found)
        }
        try {
            let ir = VerifiedIR(pkg, ".sanitizer.ll")
            for (op in ["load ", "store "]) {
                @Assert(ir.split("\n").any({ line => line.contains(op) && line.contains("sancov$_8bit_counters") }))
            }
        } catch (e: IllegalStateException) { @Fail(e.message) }
    }

    @TestCase
    func spawnPayloadOnlyAliasesVerifyInLLVM(): Unit {
        let b = CGFixture("sync")
        let pkg = b.pkg
        let initBlock = PackageInit(b)
        initBlock.Exit()
        let closure = b.CreateClassDef("sync", "Closure")
        let closureTy = b.GetClassTy(closure, ArrayList<ArenaTypeRef>())
        closure.SetType(closureTy)
        let refTy = b.GetRefTy(closureTy)
        let sig = b.GetFuncTy(ArrayList<ArenaTypeRef>([refTy]), b.GetUnitTy())
        let execute = b.CreateFunction(sig, "canonical", rawMangledName: "rawExecute", packageName: "dep")
        execute.EnableAttr(Attribute.IMPORTED)
        let aliases = [execute, execute.Alias("onSpawn"), execute.Alias("onTrySpawn")]
        let exception = b.CreateClassDef("std.core", "SpawnException")
        let exceptionTy = b.GetClassTy(exception, ArrayList<ArenaTypeRef>())
        exception.SetType(exceptionTy)
        let exceptionRef = b.GetRefTy(exceptionTy)
        let initTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([exceptionRef]), exceptionRef)
        let ctor = b.CreateFunction(initTy, "_CNat14SpawnException6<init>Hv", packageName: "std.core")
        ctor.EnableAttr(Attribute.IMPORTED)
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        exception.AddMethod(ctor)

        let launch = b.CreateFunction(sig, "launch", packageName: "sync")
        let obj = launch.Param(refTy, INVALID_LOCATION)
        let entry = CGGroup(launch).Block()
        let group = entry.group
        let normal = group.Block()
        let unwind = group.Block()
        unwind.LandingPad()
        entry.Spawn(refTy, obj, closure: aliases[1])
        entry.Spawn(refTy, obj, closure: aliases[2], successors: [normal, unwind])
        for (block in [normal, unwind]) { block.Exit() }

        let types = pkg.typeArena
        let canonical = aliases[0].id
        @Assert(types.ReadString(types.ReadFunction(canonical).name), "@canonical")
        let body = pkg.GetBody(launch.id).getOrThrow()
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            @Assert(ArenaValueTag(value) != ARENA_FUNCTION || body.ReadValue(value).meta != canonical)
        }
        for (alias in aliases) {
            let fn = b.FunctionReference(alias.id, alias.name)
            @Assert(fn.TestAttr(Attribute.IMPORTED))
            @Assert(fn.id, canonical)
        }
        let ir = VerifiedIR(pkg, ".spawn.ll")
        for (name in ["@onSpawn", "@onTrySpawn"]) {
            @Assert(ir.split("\n").any({ line => line.contains("@CJ_MCC_NewCJThreadNoReturn(") && line.contains(name) }))
        }
    }
}
