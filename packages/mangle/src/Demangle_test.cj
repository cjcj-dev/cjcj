package cjcj::mangle

import cjcj::ast.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class DemangleTest {
    // C++ anchor: cangjie_compiler/unittests/Demangle/DemangleTest.cpp:16 TEST(DemangleTest, PackageNameColonDelimiter)
    @TestCase
    public func PackageNameColonDelimiter(): Unit {
        let demangler1 = Demangler("4abc:")
        let result1 = demangler1.DemanglePackageName()
        @Expect(result1.pkgName, "abc:")

        let demangler2 = Demangler("5abc:x")
        let result2 = demangler2.DemanglePackageName()
        @Expect(result2.pkgName, "abc::x")

        let demangler3 = Demangler("7abc:xyz")
        let result3 = demangler3.DemanglePackageName()
        @Expect(result3.pkgName, "abc::xyz")
    }

    @TestCase
    public func GetIdentifier(): Unit {
        let info = DemangleInfo("<init>", DemanglerTypeKind.NAME)
        @Expect(info.GetIdentifier(), "init")
    }

    @TestCase
    public func CanonicalPrimitiveAndBase62Boundaries(): Unit {
        let half = Demangler("Dh").Demangle(isType: true)
        @Expect(half.IsValid(), true)
        @Expect(half.GetFullName("::"), "Float16")
        @Expect(Demangler("D").Demangle(isType: true).IsValid(), false)
        let tuple = Demangler("T0_iE").Demangle(isType: true)
        @Expect(tuple.IsValid(), true)
        @Expect(tuple.GetFullName("::"), "Tuple<Int32>")
        let varray = Demangler("V0_i").Demangle(isType: true)
        @Expect(varray.IsValid(), true)
        @Expect(varray.GetFullName("::"), "VArray<Int32,$1>")
    }

    @TestCase
    public func CanonicalTrailingSeparators(): Unit {
        @Expect(Demangler("2a$").DemanglePackageName().pkgName, "a/")
        let trailing = DemangleInfo("C", DemanglerTypeKind.GENERIC_CONSTRAINTS)
        trailing.args = "a,b,"
        @Expect(trailing.GetFullName("::"), ", C <: a &b &")
        let control = DemangleInfo("C", DemanglerTypeKind.GENERIC_CONSTRAINTS)
        control.args = "a,b"
        @Expect(control.GetFullName("::"), ", C <: a &b")
    }

    @TestCase
    public func ModalFunctionAndReturnHaveDistinctNames(): Unit {
        for ((symbol, expected) in [
            ("F0ilE", "(Int64) -> Int32"),
            ("F0ilEQlE", "((Int64) -> Int32) @ local?"),
            ("F0iQlElE", "(Int64) -> Int32 @ local?"),
            ("F0ilQLEE", "(Int64 @ local!) -> Int32")
        ]) {
            let result = DemangleType(symbol)
            @Expect(result.IsValid(), true)
            @Expect(result.GetFullName(), expected)
        }
    }

    @TestCase
    public func ContainerModeDoesNotChangeTheElementType(): Unit {
        for ((symbol, expected) in [
            ("V3_F0ilE", "VArray<(Int64) -> Int32,$4>"),
            ("V3_F0ilEQlE", "VArray<(Int64) -> Int32,$4> @ local?"),
            ("PF0ilEQlE", "CPointer<(Int64) -> Int32> @ local?"),
            ("A0_F0lQlEiEQLE", "RawArray<(Int32) -> Int64 @ local?>[] @ local!"),
            ("A0_A1_lQLE", "RawArray<RawArray<Int64>[][]>[] @ local!"),
            ("T1_lEQlE", "Tuple<Int64> @ local?")
        ]) {
            let result = DemangleType(symbol)
            @Expect(result.IsValid(), true)
            @Expect(result.GetFullName(), expected)
        }
    }

    @TestCase
    public func ReceiverAndParameterModesAppearInPlace(): Unit {
        for ((symbol, expected) in [
            ("_CN7default3Box2pApgHv", "Box.pA::get()"),
            ("_CN7default3Box2pApgHWLEv", "Box.pA::get(this @ local!)"),
            ("_CN7default3Box2pApsHWlElQlE", "Box.pA::set(this @ local?, Int64 @ local?)"),
            ("_CN7default14withLocalParamHlQlElQLE", "withLocalParam(Int64 @ local?, Int64 @ local!)")
        ]) {
            let result = Demangle(symbol, ".")
            @Expect(result.IsValid(), true)
            @Expect(result.GetPkgName(), "default")
            @Expect(result.GetFullName(), expected)
        }
    }

    @TestCase
    public func InvalidModePayloadDoesNotDemangleAsPlainType(): Unit {
        for (symbol in ["F0ilEQxE", "F0ilEQl", "F0ilEQE", "F0iQllElE"]) {
            @Expect(DemangleType(symbol).IsValid(), false)
        }
        @Expect(Demangle("_CN7default3Box2pApgHWuEv").IsValid(), false)
    }

    @TestCase
    public func StdAdRoundTripsAndBareStdPackageDoesNotPanic(): Unit {
        @Expect(StdPackageMangle("std.ad"), Some("aa"))
        @Expect(MANGLE_STDPKG_MAP("aa"), Some("std.ad"))
        let adDecl = Demangle("_CN" + "aa" + "3fooHv", ".")
        @Expect(adDecl.IsValid(), true)
        @Expect(adDecl.GetPkgName(), "std.ad")
        @Expect(adDecl.GetFullName(), "foo()")

        // Bare std package name with no trailing bytes must not OOB-panic.
        let bareCore = Demangler("at").DemanglePackageName()
        @Expect(bareCore.pkgName, "std.core")
        let bareAd = Demangler("aa").DemanglePackageName()
        @Expect(bareAd.pkgName, "std.ad")
        @Expect(Demangle("_CNat").IsValid(), false)
    }

    @TestCase
    public func MultiDigitOrdinalsAndLargeVArraySizesRoundTrip(): Unit {
        @Expect(DecimalToManglingNumber("63"), "01_")
        @Expect(DecimalToManglingNumber("64"), "11_")

        let v63 = DemangleType("V01_i")
        @Expect(v63.IsValid(), true)
        @Expect(v63.GetFullName(), "VArray<Int32,$63>")

        let v64 = DemangleType("V11_i")
        @Expect(v64.IsValid(), true)
        @Expect(v64.GetFullName(), "VArray<Int32,$64>")

        let mangler = BaseMangler()
        let int32Ty = Ty(TypeKind.TYPE_INT32)
        let sizeA: Int64 = 2147483648
        let sizeB: Int64 = 2147483649
        let mangledA = mangler.MangleVArrayType(VArrayTy(int32Ty, sizeA), ArrayList<String>(), false)
        let mangledB = mangler.MangleVArrayType(VArrayTy(int32Ty, sizeB), ArrayList<String>(), false)
        @Expect(mangledA != mangledB, true)
        @Expect(mangledA != "Vi", true)
        @Expect(mangledB != "Vi", true)

        let demangledA = DemangleType(mangledA)
        let demangledB = DemangleType(mangledB)
        @Expect(demangledA.IsValid(), true)
        @Expect(demangledA.GetFullName(), "VArray<Int32,$2147483648>")
        @Expect(demangledB.IsValid(), true)
        @Expect(demangledB.GetFullName(), "VArray<Int32,$2147483649>")

        // Overflowing base62 ordinal is rejected cleanly instead of overflowing Int64.
        @Expect(DemangleType("Vzzzzzzzzzzzz_i").IsValid(), false)
    }

    @TestCase
    public func TruncatedSymbolsNeverReadPastTheInput(): Unit {
        for (symbol in [
            "_CN7default3Box2pApgHWuEv",
            "_CN7default5probeHD",
            "_CN7default3fooK0_",
            "_CN7default3fooK0_IlEHlE",
            "_CNat5ArrayIlE4sizeHv",
            "_CGP7defaultiiHv"
        ]) {
            for (length in 0..=symbol.size) {
                let prefix = symbol[0..length]
                Demangle(prefix)
                DemangleType(prefix)
                DeCompression(prefix).CJMangledDeCompression()
            }
        }
        @Expect(Demangler("N").Demangle().IsValid(), false)
        @Expect(Demangle("_C").IsValid(), false)
        @Expect(Demangle("_CN7default5probeHD").IsValid(), false)
    }

    @TestCase
    public func DecompressionNamesStayInsideTheInput(): Unit {
        let decompression = DeCompression("")
        for ((name, end) in [("3foo", 4), ("3foobar", 4), ("12abcdefghijkl", 14), ("4foo", 0),
            ("99999999999999999999foo", 0), ("foo", 0)]) {
            @Expect(decompression.ForwardName(StringRef(name)), end)
        }
        // A prefix that runs off either string is a mismatch, not a match.
        @Expect(decompression.IsSamePrefix(StringRef("_C"), "_C", 0), true)
        @Expect(decompression.IsSamePrefix(StringRef("_"), "_C", 0), false)
        @Expect(decompression.IsSamePrefix(StringRef("_C"), "_", 0), false)
    }
}
