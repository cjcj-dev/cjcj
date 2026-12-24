package cjcj::codegen

import cjcj::option.GlobalOptions
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux"]
@Test
class CrossPackageLinkTest {
    private func Run(tool: String, args: Array<String>): String {
        let (rc, out, err) = executeWithOutput(tool, args)
        if (rc != 0) { throw Exception(tool + ": " + String.fromUtf8(out) + String.fromUtf8(err)) }
        return String.fromUtf8(out)
    }

    private func CheckLink(leaf: String, provider: String, caller: String, requiredSymbol!: String = "",
        checkO0!: Bool = false, expectedIR!: String = "", definedSymbol!: String = ""): Unit {
        let cjc = getVariable("CJCJ_CUTOVER_TEST_CJC") ?? return
        let sdk = getVariable("CANGJIE_HOME").getOrThrow()
        let target = GlobalOptions().GetCangjieLibHostPathName()
        let lib = sdk + "/lib/" + target
        let dir = Directory.createTemp(".").toString()
        try {
            File.writeTo(dir + "/pkgC.cj", ("package pkgC\n" + leaf).toArray())
            File.writeTo(dir + "/pkgB.cj", ("package pkgB\nimport pkgC.*\n" + provider).toArray())
            File.writeTo(dir + "/pkgA.cj", ("package pkgA\nimport pkgB.*\n" + caller).toArray())
            Run(cjc, ["-O0", "--output-type=dylib", dir + "/pkgC.cj", "-o", dir + "/libpkgC.so"])
            Run(cjc, ["-O2", "--output-type=dylib", dir + "/pkgB.cj", "--import-path=" + dir,
                "-L", dir, "-lpkgC", "-o", dir + "/libpkgB.so"])
            // Exercise both CHIR inlining and LLVM's available_externally bodies.
            let optimized = [["-O2"], ["-O2", "--fno-chir-function-inlining"]]
            let modes = if (checkO0) { optimized.concat([["-O0"]]) } else { optimized }
            let dump = if (expectedIR.isEmpty()) { Array<String>() } else { ["--dump-ir", "--dump-to-screen"] }
            for (flags in modes) {
                let ir = Run(cjc, flags.concat(dump).concat(["--output-type=staticlib", dir + "/pkgA.cj",
                    "--import-path=" + dir, "-o", dir + "/libpkgA.a"]))
                if (!expectedIR.isEmpty()) { @Expect(ir.contains(expectedIR)) }
                let undefined = Run("nm", ["-u", dir + "/libpkgA.a"])
                @Expect(!undefined.contains("pkgC"))
                if (!requiredSymbol.isEmpty()) { @Expect(undefined.contains(requiredSymbol)) }
                // CHIR inlining can absorb every instance, so look for one only without it.
                if (!definedSymbol.isEmpty() && flags.contains("--fno-chir-function-inlining")) {
                    @Expect(Run("nm", ["--defined-only", dir + "/libpkgA.a"]).contains(definedSymbol))
                }
                Run("cc", ["-shared", "-Wl,--no-undefined", "-Wl,--no-copy-dt-needed-entries",
                    lib + "/cjstart.o", "-Wl,--whole-archive",
                    dir + "/libpkgA.a", "-Wl,--no-whole-archive", "-L", dir, "-lpkgB",
                    "-L", sdk + "/runtime/lib/" + target, "-lcangjie-std-collection", "-lcangjie-std-core",
                    "-lcangjie-runtime",
                    "-o", dir + "/libpkgA.so"])
            }
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func sharedLibraryLinksWithOnlyDirectDependency(): Unit {
        CheckLink("""
            public class Builder {
                private var count: Int64 = 0
                public func reset(): Unit { count = 0 }
            }
            """, """
            let builder = Builder()
            public func serialize(): Unit { builder.reset() }
            """, "public func run(): Unit { serialize() }")
    }

    @TestCase
    func constFunctionAvailableForEvaluationAndCalledAtRuntime(): Unit {
        CheckLink("""
            public const func sum(x: Int64): Int64 {
                if (x <= 1) { x } else { x + sum(x - 1) }
            }
            """, "public const func read(x: Int64): Int64 { sum(x) }", """
            public const check = read(4)
            public func run(x: Int64): Int64 { read(x) }
            """)
    }

    @TestCase
    func genericConstFunctionUsesProviderAtRuntime(): Unit {
        CheckLink("""
            public const func sum(x: Int64): Int64 {
                if (x <= 1) { x } else { x + sum(x - 1) }
            }
            """, "public const func read<T>(x: T, n: Int64): Int64 { sum(n) }", """
            public const check = read(2, 4)
            public func run(x: Int64): Int64 { read(x, x) }
            """, requiredSymbol: "pkgB4readIG_", checkO0: true)
    }

    @TestCase
    func genericConstFunctionThroughImportedWrapper(): Unit {
        // The type test requires a concrete instance. Ignoring x lets the generic body fold too.
        CheckLink("""
            public const func sum(x: Int64): Int64 {
                if (x <= 1) { x } else { x + sum(x - 1) }
            }
            """, """
            public const func read<T>(x: T, n: Int64): Int64 { if (x is Int64) { sum(n) } else { 0 } }
            public const func wrap(n: Int64): Int64 { read(n, n) }
            """, """
            public const check = wrap(4)
            public func run(x: Int64): Int64 { wrap(x) }
            """, requiredSymbol: "pkgB4wrapH", checkO0: true,
            expectedIR: "@_CN4pkgA5checkE = weak_odr constant i64 10,")
    }

    @TestCase
    func virtualCallUsesIntroducingClass(): Unit {
        CheckLink("public open class Base { public open func value(): Int64 { 1 } }", """
            public open class Derived <: Base { public open override func value(): Int64 { 2 } }
            public func read(x: Derived): Int64 { x.value() }
            """, "public func run(x: Derived): Int64 { read(x) }")
    }

    @TestCase
    func virtualCallUsesInstantiatedIntroducingClass(): Unit {
        CheckLink("public class Item {}", """
            public open class GenericBase<T> { public open func value(): Int64 { 1 } }
            public open class Derived <: GenericBase<Item> { public open override func value(): Int64 { 2 } }
            public func read(x: Derived): Int64 { x.value() }
            """, "public func run(x: Derived): Int64 { read(x) }", requiredSymbol: "pkgB4readH", checkO0: true)
    }

    @TestCase
    func genericFunctionUsesProviderSymbol(): Unit {
        CheckLink("public func reset(): Unit {}", """
            public func read<T>(x: T): T {
                reset()
                x
            }
            """, "public func run(x: Int64): Int64 { read(x) }")
    }

    @TestCase
    func genericMethodUsesProviderSymbol(): Unit {
        CheckLink("public func reset(): Unit {}", """
            public class Reader {
                public func read<T>(x: T): T {
                    reset()
                    x
                }
            }
            """, "public func run(r: Reader, x: Int64): Int64 { r.read(x) }")
    }

    @TestCase
    func genericFieldTypeInfo(): Unit {
        CheckLink("public class Item {}", """
            public class Container<T> { public let item: Item = Item() }
            public func check(x: Any): Bool { x is Container<Int64> }
            """, "public func run(x: Any): Bool { check(x) }")
    }

    @TestCase
    func genericSuperclassTypeInfo(): Unit {
        CheckLink("public open class Base {}", """
            public class Derived<T> <: Base {}
            public func check(x: Any): Bool { x is Derived<Int64> }
            """, "public func run(x: Any): Bool { check(x) }")
    }

    @TestCase
    func genericInheritedFieldTypeInfo(): Unit {
        CheckLink("public class Item {}", """
            public open class Base { public let item: Item = Item() }
            public class Derived<T> <: Base {}
            public func check(x: Any): Bool { x is Derived<Int64> }
            """, "public func run(x: Any): Bool { check(x) }", requiredSymbol: "pkgB5checkH", checkO0: true)
    }

    @TestCase
    func genericEnumPayloadTypeInfo(): Unit {
        CheckLink("public class Item {}", """
            public enum Choice<T> { Empty | Other(Item) }
            public func check(x: Any): Bool { x is Choice<Int64> }
            """, "public func run(x: Any): Bool { check(x) }")
    }

    @TestCase
    func constructorUsesDeclaredInterfaceType(): Unit {
        // The implicit conversion can disappear during optimization. Verify the constructor call itself too.
        CheckLink("public interface Marker {}", """
            public struct Item <: Marker {}
            public class Container { public let item: Marker = Item() }
            """, "public func run(): Any { Container() }", requiredSymbol: "pkgB9Container6<init>")
    }

    @TestCase
    func hiddenGenericArgumentStaysInProvider(): Unit {
        // pkgA can instantiate ArrayList, but only pkgB can name Item's TypeInfo.
        CheckLink("""
            import std.collection.ArrayList
            public class Item { public init() {} }
            public interface Recorder {
                func count(): Int64 {
                    let items = ArrayList<Item>()
                    items.add(Item())
                    items.size
                }
            }
            """, """
            public class Session <: Recorder { public init() {} }
            public func open(): Int64 { Session().count() }
            """, """
            import std.collection.ArrayList
            public func run(): Int64 { ArrayList<Int64>().size + open() }
            """, requiredSymbol: "pkgB")
    }

    @TestCase
    func directGenericArgumentIsInstantiated(): Unit {
        CheckLink("", "public class Item { public init() {} }", """
            import std.collection.ArrayList
            public class Local {}
            public func run(): Int64 {
                let imported = ArrayList<Item>()
                imported.add(Item())
                let local = ArrayList<Local>()
                local.add(Local())
                imported.size + local.size
            }
            """, requiredSymbol: "pkgB:Item.ti", definedSymbol: "pkgB4Item")
    }
}
