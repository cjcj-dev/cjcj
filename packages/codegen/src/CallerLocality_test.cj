package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let CALLER_LOCALITY_PACKAGE = "caller_locality_test"

private func MakeLocalityFunction(c: ArenaCGDeclarations, name: String): ArenaFunction {
    let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetUnitTy()), name,
        packageName: CALLER_LOCALITY_PACKAGE)
    CGGroup(fn).Block().Exit()
    return fn
}

private func Names(functions: ArrayList<ArenaFunction>): Array<String> {
    let result = ArrayList<String>()
    for (fn in functions) { result.add(fn.GetIdentifierWithoutPrefix()) }
    return result.toArray()
}

private func BuildCallerLocalityFixture(): (ChirArenaPackage, ArenaFunction, ArenaFunction, ArenaFunction) {
    let c = CGFixture(CALLER_LOCALITY_PACKAGE)
    let unit = c.GetUnitTy()
    let callee = MakeLocalityFunction(c, "callee")
    let unrelated = MakeLocalityFunction(c, "unrelated")
    let caller = MakeLocalityFunction(c, "caller")
    let callerEntry = CGGroup(caller).Block()
    callerEntry.Apply(unit, callee)
    callerEntry.Exit()
    return (c.pkg, caller, callee, unrelated)
}

@Test
class CallerLocalityTest {
    @TestCase
    func repeatedOrdersAreDeterministic(): Unit {
        let (pkg, caller, callee, unrelated) = BuildCallerLocalityFixture()
        let original = ArrayList<ArenaFunction>()
        original.add(callee)
        original.add(unrelated)
        original.add(caller)
        let expected = [caller.GetIdentifierWithoutPrefix(), callee.GetIdentifierWithoutPrefix(),
            unrelated.GetIdentifierWithoutPrefix()]
        for (_ in 0..8) {
            let actual = Names(CallerLocalityFunctionOrder(original, FrozenPackage(pkg)))
            @Expect(actual, expected)
        }
    }

    @TestCase
    func callerAndLocalCalleeAreAdjacentInEmittedIR(): Unit {
        let (pkg, caller, callee, unrelated) = BuildCallerLocalityFixture()
        let arena = FrozenPackage(pkg)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = OptimizationLevel.O2
        let context = TestCodeGenContext(arena, options, false, DiagnosticEngine())
        let part = SubCHIRPackage(1)
        part.AddFunction(callee)
        part.AddFunction(unrelated)
        part.AddFunction(caller)
        let module = CGModule(part, context)
        try {
            context.SetArenaOwners(ArrayList<SubCHIRPackage>([part]))
            GenSubCHIRPackage(module)
            module.FinalizeDebugInfo()
            let definitions = module.GetLLVMModule().getOrThrow().PrintToString().split("\n").filter({ line =>
                line.startsWith("define ") && !line.contains("define private i32")
            }).toArray()
            var callerIndex = -1
            var calleeIndex = -1
            for (i in 0..definitions.size) {
                if (definitions[i].contains(GetCodeGenGlobalName(caller))) { callerIndex = i }
                if (definitions[i].contains(GetCodeGenGlobalName(callee))) { calleeIndex = i }
            }
            @Expect(callerIndex >= 0, true)
            @Expect(calleeIndex, callerIndex + 1)
        } finally {
            module.Clear()
        }
    }

    @TestCase
    func mutualRecursionTerminatesAndKeepsEveryFunction(): Unit {
        let c = CGFixture(CALLER_LOCALITY_PACKAGE + "_cycle")
        let unit = c.GetUnitTy()
        let root = MakeLocalityFunction(c, "root")
        let left = MakeLocalityFunction(c, "left")
        let right = MakeLocalityFunction(c, "right")
        let rootEntry = CGGroup(root).Block()
        rootEntry.Apply(unit, left)
        rootEntry.Exit()
        let leftEntry = CGGroup(left).Block()
        leftEntry.Apply(unit, right)
        leftEntry.Exit()
        let rightEntry = CGGroup(right).Block()
        rightEntry.Apply(unit, left)
        rightEntry.Exit()
        let original = ArrayList<ArenaFunction>()
        original.add(right)
        original.add(left)
        original.add(root)
        let ordered = CallerLocalityFunctionOrder(original, FrozenPackage(c.pkg))
        @Expect(Names(ordered), [root.GetIdentifierWithoutPrefix(), left.GetIdentifierWithoutPrefix(),
            right.GetIdentifierWithoutPrefix()])
        @Expect(ordered.size, 3)
    }
}
