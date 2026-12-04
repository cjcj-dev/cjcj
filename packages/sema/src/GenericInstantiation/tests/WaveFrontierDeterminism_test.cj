package cjcj::sema.GenericInstantiation.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.{CompileSource, RequireFirstPackage}
import cjcj::frontend.CompileStage
import cjcj::mangle.CHIRMangler
import cjcj::option.{MaybeUInt64, OptimizationLevel}
import cjcj::sema.GenericInstantiation.*

private func runGIWithJobs(code: String, jobs: UInt64): (ArrayList<String>, Int64, Int64, UInt64) {
    let result = CompileSource(code, stage: CompileStage.DESUGAR_AFTER_SEMA)
    @Assert(result.ok)
    let pkg = RequireFirstPackage(result)
    for (file in pkg.files) {
        file.fileName = "wave_determinism.cj"
        file.fileHash = 0x57415645u64
    }
    let ci = result.instance.faithfulSemaInstance.getOrThrow()
    ci.globalOptions.optimizationLevel = OptimizationLevel.O2
    ci.globalOptions.jobs = MaybeUInt64(jobs)
    let manager = GenericInstantiationManager(ci, result.instance.testManager.getOrThrow().GetImpl())
    manager.ResetGenericInstantiationStage()
    manager.GenericInstantiatePackage(pkg)

    let mangler = CHIRMangler(false)
    mangler.CollectLocalDecls(mangler.PrepareContextForPackage(pkg), pkg)
    let names = ArrayList<String>()
    let nonInternalFuncs = [0]
    let remainingBoxed = [0]
    for (decl in pkg.genericInstantiatedDecls) {
        if (decl.IsNominalDecl() || decl is FuncDecl) {
            names.add(mangler.Mangle(decl))
        }
        Walker(decl, localVisits: true, visitPre: { node: Node =>
            if ((let Some(fd) <- (node as FuncDecl)) && fd.linkage != Linkage.INTERNAL) {
                nonInternalFuncs[0]++
            }
            if (node.TestAttr(Attribute.NEED_AUTO_BOX)) {
                remainingBoxed[0]++
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
    return (names, nonInternalFuncs[0], remainingBoxed[0], ci.diag.getOrThrow().GetErrorCount())
}

@Test
class WaveFrontierDeterminismTest {
    @TestCase
    func serialAndParallelGIProduceIdenticalInstantiationsAndMangledNames(): Unit {
        let code = """
            import std.collection.{ArrayList, HashMap}

            interface Marker {
                func mark(): Int64
            }
            interface Scorer {
                func score<U>(seed: U): Int64
            }
            class Tag <: Marker {
                public func mark(): Int64 { 11 }
            }
            class Box<T> <: Scorer {
                let value: T
                init(v: T) { value = v }
                func get(): T { value }
                func project<U>(other: U): U { other }
                public func score<U>(seed: U): Int64 { 3 }
            }
            extend<T> Box<T> where T <: Marker {
                func markedScore(): Int64 { value.mark() }
            }
            extend<T> Box<T> {
                func baseScore(): Int64 { 5 }
            }
            class Node<T> {
                func selfNode(): Node<T> { this }
            }
            enum Choice<T> {
                | SomeVal(T)
                | Empty
                func count(): Int64 {
                    match (this) {
                        case SomeVal(_) => 1
                        case Empty => 0
                    }
                }
            }
            func again<T>(x: T, stop: Bool): T {
                if (stop) { x } else { again<T>(x, true) }
            }
            func outer<T>(x: T): T {
                func inner<U>(a: T, b: U): T { a }
                func via<V>(a: T, b: V): T { inner<Int64>(a, 0) }
                let y = via<Bool>(x, true)
                inner<Bool>(y, true)
            }
            func addPair<T>(a: T, b: T): T where T <: Equatable<T> {
                if (a == b) { a } else { b }
            }
            func invokeScore<T>(s: T): Int64 where T <: Scorer {
                s.score<Bool>(true)
            }
            func choose<T>(x: T, fallback!: ?T = None): T { x }

            main(): Int64 {
                let list = ArrayList<Int64>([1, 2, 3])
                let map = HashMap<String, ArrayList<Int64>>()
                map["a"] = list
                let n = Node<Int64>().selfNode()
                let b1 = Box<Tag>(Tag())
                let b2 = Box<Int64>(7)
                let c = Choice<Int64>.SomeVal(9)
                let r = outer<Int64>(again<Int64>(choose<Int64>(addPair<Int64>(4, 4)), false))
                b1.markedScore() + b1.baseScore() + b2.get() + b2.project<Int64>(2) +
                    invokeScore(b2) + c.count() + r + list.size
            }
            """
        let (serialNames, serialNonInt, serialBoxed, serialErrs) = runGIWithJobs(code, 1u64)
        let (parallelNames1, parallelNonInt, parallelBoxed, parallelErrs) = runGIWithJobs(code, 8u64)
        let (parallelNames2, _, _, parallelErrs2) = runGIWithJobs(code, 8u64)

        @Expect(serialErrs, 0u64)
        @Expect(parallelErrs, 0u64)
        @Expect(parallelErrs2, 0u64)
        @Expect(serialNonInt, 0)
        @Expect(parallelNonInt, 0)
        @Expect(serialBoxed, 0)
        @Expect(parallelBoxed, 0)
        @Assert(serialNames.size > 10)
        @Assert(parallelNames1.size, serialNames.size)
        @Assert(parallelNames2.size, serialNames.size)
        // Repeated parallel runs produce bit-identical order and mangled names.
        for (i in 0..parallelNames1.size) {
            @Expect(parallelNames2[i], parallelNames1[i])
        }
        // Serial (jobs=1) and parallel (jobs=8) produce the exact same instantiated decl
        // set and mangled names (including extend indices and local function ordinals).
        let serialSet = HashSet<String>(serialNames)
        let parallelSet = HashSet<String>(parallelNames1)
        @Expect(serialSet.size, serialNames.size)
        @Expect(parallelSet.size, parallelNames1.size)
        for (name in serialNames) {
            @Expect(parallelSet.contains(name))
        }
        for (name in parallelNames1) {
            @Expect(serialSet.contains(name))
        }
    }
}
