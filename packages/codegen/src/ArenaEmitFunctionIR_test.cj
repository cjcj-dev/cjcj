package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::chir.opt.ArenaClosureConversion
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.env.getVariable
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaEmitFunctionIRTest {
    private func BuildSharedExitFixture(): ChirArenaWirePackage {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage("test.cc")
        let intType = c.GetInt64Ty()
        let unit = c.GetUnitTy()
        let callback = c.GetFuncTy(ArrayList<Type>(), unit)
        let host = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), intType), "_C4host", packageName: "test.cc")
        let root = FixtureGroup(b, host)
        let entry = root.Block()
        let normal = root.Block()
        let exceptional = root.Block()
        let shared = root.Block()
        exceptional.SetExceptions(ArrayList<ClassType>())

        let callbacks = entry.Allocate(c.GetRefTy(callback), callback)
        let allocation = entry.TryAllocate(c.GetRefTy(intType), intType, normal, exceptional)
        let ret = allocation
        let callbackSlot = callbacks
        ret.ReturnSlot()

        let seven = normal.Constant(intType, IntLiteral(intType, 7u64))
        normal.Store(seven, ret)
        for ((parent, name) in [(normal, "_CLwriteReturnSlot"), (exceptional, "_CLnoop")]) {
            let body = FixtureGroup(b, host)
            let lambda = parent.Lambda(body, callback, callback, identifier: name, srcCodeIdentifier: name)
            let child = body.Block()
            if (parent.id == normal.id) {
                let nine = child.Constant(intType, IntLiteral(intType, 9u64))
                child.Store(nine, ret)
            }
            child.Exit()
            parent.Store(lambda, callbackSlot)
            parent.Jump(shared)
        }
        let selected = shared.Load(callback, callbackSlot)
        shared.Apply(unit, selected)
        shared.Exit()

        let literalInit = b.CreateFunction(callback, "_C11literalInit", packageName: "test.cc")
        let initBody = FixtureGroup(b, literalInit)
        let initEntry = initBody.Block()
        initEntry.Exit()
        pkg.SetPackageLiteralInitFunc(literalInit)
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        ArenaClosureConversion.RunOnPackage(arena)
        return arena.ToWirePackage()
    }

    @TestCase
    func sharedExitReturnBoxPassesLLVMVerifier(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        // The delivery runner can supply the same converted package exercised by BCHIR.
        let arena = if (let Some(fixture) <- getVariable("CJCJ_CHIR_NATIVE_TEST_FIXTURE")) {
            ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(fixture))
        } else {
            let buffer = ChirArenaSerializer.Serialize(BuildSharedExitFixture())
            try {
                ChirArenaDeserializer.DeserializePackage(buffer.GetBufferPointer(), buffer.size)
            } finally { buffer.close() }
        }
        let pkg = ChirArenaDeserializer.ProjectPluginDeclarations(arena, builder)
        let functions = pkg.GetGlobalFunctionsRef().filter({ fn => arena.FindFunctionId(fn).isSome() })
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = OptimizationLevel.O0
        let diag = DiagnosticEngine()
        let context = TestCodeGenContext(pkg, options, false, diag, arenaPackage: Some(arena))
        let part = SubCHIRPackage(1)
        for (fn in functions) { part.AddFunction(context.arenaDeclarations.FixtureFunction(fn)) }
        let module = CGModule(part, context)
        try {
            for (fn in functions) {
                let id = arena.FindFunctionId(fn).getOrThrow()
                @Expect(arena.HasBody(id))
                EmitFunctionIR(module, fn)
                @Assert(!arena.HasBody(id))
            }
            module.FinalizeDebugInfo()
            let llvm = module.GetLLVMModule().getOrThrow()
            let ir = llvm.PrintToString()
            @Assert(ir.contains("@_C4host("))
            @Assert(ir.contains("invoke "))
            @Assert(ir.contains("landingpad "))
            if (let Some(opt) <- getVariable("CJCJ_CHIR_NATIVE_TEST_OPT")) {
                let output = getVariable("CJCJ_CHIR_NATIVE_TEST_IR").getOrThrow()
                @Assert(FileUtil.WriteToFile(output, ir))
                let rc = execute(opt, ["-passes=verify", "-disable-output", output])
                @Assert(FileUtil.WriteToFile(output + ".opt.rc", rc.toString() + "\n"))
                @Assert(rc, 0)
            }
            let verified = VerifyModule(llvm)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
        } finally {
            module.Clear()
        }
    }
}
