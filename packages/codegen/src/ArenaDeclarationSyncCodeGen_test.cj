package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OutputMode, TripleInfo}
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.env.getVariable
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationSyncCodeGenTest {
    private func Entry(b: CHIRBuilder, fn: Function): Block {
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        return b.CreateBlock(group)
    }

    private func AddResetDeclaration(b: CHIRBuilder): Unit {
        let c = b.context
        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = c.GetClassTy(anyDef, ArrayList<Type>())
        anyDef.SetType(anyTy)
        let ptr = c.GetCPointerTy(c.GetUnitTy())
        let args = ArrayList<Type>([c.GetRefTy(anyTy), c.GetCPointerTy(c.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(c.GetFuncTy(args, c.GetInt32Ty()), "reportResetFailureV1",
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
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("sync")
        let args = ArrayList<Type>()
        let unit = c.GetUnitTy()
        let intTy = c.GetInt32Ty()
        let signature = c.GetFuncTy(args, unit)
        let raw = b.CreateFunction(c.GetFuncTy(args, intTy, isCFunc: true), "rawExport",
            srcCodeIdentifier: "publicExport", packageName: "sync")
        let rawEntry = Entry(b, raw)
        let slot = b.CreateAllocate(c.GetRefTy(intTy), intTy, rawEntry)
        let seven = b.CreateConstant(intTy, IntLiteral(intTy, 7u64), rawEntry)
        let dest = slot.GetResult().getOrThrow()
        raw.SetReturnValue(dest)
        rawEntry.AppendExpressions(ArrayList<Expression>([slot, seven,
            b.CreateStore(seven.GetResult().getOrThrow(), dest, rawEntry)]))
        rawEntry.AppendTerminator(b.CreateExit(None, rawEntry))

        let initFn = b.CreateFunction(c.GetFuncTy(args, c.GetVoidTy()), "_CGP4synciiHv", packageName: "sync")
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        pkg.SetPackageInitFunc(initFn)
        let entry = Entry(b, initFn)
        let lambda = b.CreateLambda(signature, signature, entry, identifier: "_CLdirect", srcCodeIdentifier: "direct")
        entry.AppendNonTerminatorExpression(lambda)
        let child = b.CreateBlockGroup(initFn)
        lambda.InitBody(child)
        let block = b.CreateBlock(child)
        block.AppendTerminator(b.CreateExit(None, block))
        entry.AppendNonTerminatorExpression(b.CreateApply(unit, lambda.GetResult().getOrThrow(), FuncCallContext(), entry))
        for (suffix in ["First", "Second"]) {
            let fn = b.CreateFunction(signature, "call" + suffix, rawMangledName: "rawCall", packageName: "dep")
            fn.EnableAttr(Attribute.IMPORTED)
            let gv = b.CreateGlobalVar(c.GetRefTy(intTy), "data" + suffix, rawMangledName: "rawData", packageName: "dep")
            gv.EnableAttr(Attribute.IMPORTED)
            entry.AppendNonTerminatorExpression(b.CreateApply(unit, fn, FuncCallContext(), entry))
            entry.AppendNonTerminatorExpression(b.CreateLoad(intTy, gv, entry))
        }
        entry.AppendTerminator(b.CreateExit(None, entry))
        AddResetDeclaration(b)

        let arena = BuildArenaPhase5BPackage(pkg)
        ArenaClosureConversion.RunOnPackage(arena)
        ArenaCFFIFuncWrapper().RunOnPackage(arena)
        let cold = CHIRBuilder(CHIRContext())
        let synced = cold.CreatePackage("sync")
        SyncArenaDeclarationsToColdPackage(arena, synced, cold)
        @Assert(synced.GetGlobalFuncsWithBody().isEmpty())
        let types = arena.typeArena
        let lifted = synced.TryGetGlobalFunc("@_CLdirect").getOrThrow()
        let wrapper = synced.TryGetGlobalFunc("@publicExport").getOrThrow()
        @Assert(wrapper.IsCFFIWrapper())
        @Assert(HasIdOnlyCall(arena.GetBody(types.ImportFunctionDecl(initFn)).getOrThrow(), types.ImportFunctionDecl(lifted)))
        @Assert(HasIdOnlyCall(arena.GetBody(types.ImportFunctionDecl(wrapper)).getOrThrow(), types.ImportFunctionDecl(raw)))
        let before = arena.ToWirePackage()
        let typeCount = types.TypeCount()
        let symbols = ArenaCodeGenSymbols(arena, synced, cold.context)
        let after = arena.ToWirePackage()
        @Expect(types.TypeCount(), typeCount)
        @Expect(after.functions.size, before.functions.size)
        @Expect(after.definitions, before.definitions)
        @Expect(after.globals, before.globals)
        let fnId = types.ImportFunctionDecl(synced.TryGetGlobalFunc("@callFirst").getOrThrow())
        let gvId = types.ImportGlobal(synced.TryGetGlobalVar("@dataFirst").getOrThrow())
        let canonical = types.ReadFunction(fnId).name
        @Assert(refEq(symbols.FunctionReference(fnId, ARENA_INVALID_ID), symbols.FunctionReference(fnId, canonical)))
        for (suffix in ["First", "Second"]) {
            let fn = symbols.FunctionReference(fnId, types.strings.Intern("@call" + suffix))
            let gv = symbols.GlobalReference(gvId, types.strings.Intern("@data" + suffix))
            @Assert(refEq(fn, synced.TryGetGlobalFunc("@call" + suffix).getOrThrow()))
            @Assert(refEq(gv, synced.TryGetGlobalVar("@data" + suffix).getOrThrow()))
        }
        @ExpectThrows[IllegalStateException](symbols.FunctionReference(fnId, types.strings.Intern("@unknown")))

        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        let diag = DiagnosticEngine()
        let modules = GenPackageModules(CHIRData(cold.context, synced), options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), arenaPackage: Some(arena))
        try {
            @Assert(modules.size, 1)
            let module = modules[0]
            let ir = module.PrintToString()
            for (callee in ["@rawExport(", "@_CLdirect(", "@callFirst(", "@callSecond("]) {
                @Assert(ir.split("\n").any({ line => line.contains("call ") && line.contains(callee) }))
            }
            let verified = VerifyModule(module)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            if (let Some(opt) <- getVariable("CJCJ_CHIR_NATIVE_TEST_OPT")) {
                let output = getVariable("CJCJ_CHIR_NATIVE_TEST_IR").getOrThrow() + ".declarations.ll"
                @Assert(FileUtil.WriteToFile(output, ir))
                @Assert(execute(opt, ["-passes=verify", "-disable-output", output]), 0)
            }
        } finally { ClearPackageModules(modules) }
    }
}
