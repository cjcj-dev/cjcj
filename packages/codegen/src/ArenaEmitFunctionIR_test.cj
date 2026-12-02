package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.core.Box as CoreBox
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
        let root = b.CreateBlockGroup(host)
        host.InitBody(root)
        let entry = b.CreateBlock(root)
        let normal = b.CreateBlock(root)
        let exceptional = b.CreateBlock(root)
        let shared = b.CreateBlock(root)
        exceptional.SetExceptions(ArrayList<ClassType>())

        let callbacks = b.CreateAllocate(c.GetRefTy(callback), callback, entry)
        entry.AppendNonTerminatorExpression(callbacks)
        let allocation = b.CreateTryAllocate(c.GetRefTy(intType), intType, normal, exceptional, entry)
        entry.AppendTerminator(allocation)
        let ret = allocation.GetResult().getOrThrow()
        let callbackSlot = callbacks.GetResult().getOrThrow()
        host.SetReturnValue(ret)

        let seven = b.CreateConstant(intType, IntLiteral(intType, 7u64), normal)
        normal.AppendNonTerminatorExpression(seven)
        normal.AppendNonTerminatorExpression(b.CreateStore(seven.GetResult().getOrThrow(), ret, normal))
        for ((parent, name) in [(normal, "_CLwriteReturnSlot"), (exceptional, "_CLnoop")]) {
            let lambda = b.CreateLambda(callback, callback, parent, identifier: name, srcCodeIdentifier: name)
            parent.AppendNonTerminatorExpression(lambda)
            let body = b.CreateBlockGroup(host)
            lambda.InitBody(body)
            let child = b.CreateBlock(body)
            if (parent == normal) {
                let nine = b.CreateConstant(intType, IntLiteral(intType, 9u64), child)
                child.AppendNonTerminatorExpression(nine)
                child.AppendNonTerminatorExpression(b.CreateStore(nine.GetResult().getOrThrow(), ret, child))
            }
            child.AppendTerminator(b.CreateExit(None, child))
            parent.AppendNonTerminatorExpression(b.CreateStore(lambda.GetResult().getOrThrow(), callbackSlot, parent))
            parent.AppendTerminator(b.CreateGoTo(shared, parent))
        }
        let selected = b.CreateLoad(callback, callbackSlot, shared)
        shared.AppendNonTerminatorExpression(selected)
        shared.AppendNonTerminatorExpression(b.CreateApply(unit, selected.GetResult().getOrThrow(), FuncCallContext(),
            shared))
        shared.AppendTerminator(b.CreateExit(None, shared))

        let literalInit = b.CreateFunction(callback, "_C11literalInit", packageName: "test.cc")
        let initBody = b.CreateBlockGroup(literalInit)
        literalInit.InitBody(initBody)
        let initEntry = b.CreateBlock(initBody)
        initEntry.AppendTerminator(b.CreateExit(None, initEntry))
        pkg.SetPackageLiteralInitFunc(literalInit)
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        ArenaClosureConversion.RunOnPackage(arena)
        return arena.ToWirePackage()
    }

    @TestCase
    func sharedExitReturnBoxPassesLLVMVerifier(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        // The delivery runner can supply the same converted package exercised by BCHIR.
        if (let Some(fixture) <- getVariable("CJCJ_CHIR_NATIVE_TEST_FIXTURE")) {
            let phase = CoreBox<ToCHIRPhase>(ToCHIRPhase.RAW)
            @Assert(CHIRDeserializer.Deserialize(fixture, builder, phase))
        } else {
            try (buffer = CHIRSerializer.Serialize(BuildSharedExitFixture())) {
                @Assert(CHIRDeserializer.Deserialize(buffer.GetBufferPointer(), buffer.size, builder))
            }
        }
        let pkg = builder.context.GetCurPackage().getOrThrow()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let functions = pkg.GetGlobalFuncsWithBody()
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = OptimizationLevel.O0
        let diag = DiagnosticEngine()
        let context = CGPkgContext(CHIRData(builder.context, pkg), options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), CachedMangleMap(), arenaPackage: Some(arena))
        let part = SubCHIRPackage(1)
        for (fn in functions) { part.AddFunction(fn) }
        let module = CGModule(part, context)
        try {
            for (fn in functions) {
                let id = arena.FindFunctionId(fn).getOrThrow()
                builder.context.FreeMemoryInFunc(fn.GetBody().getOrThrow())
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
