package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ColdNoReturnSignatureTest {
    @TestCase
    public func coversAllColdNoReturnSignatureCases(): Unit {
        let context = CHIRContext()
        let nothing: Type = context.GetNothingType()
        let unit: Type = context.GetUnitTy()
        @Expect(IsColdNoReturnSignature(true, false, Some(nothing)), true)
        @Expect(IsColdNoReturnSignature(false, false, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, true, Some(nothing)), false)
        @Expect(IsColdNoReturnSignature(true, false, Some(unit)), false)
        @Expect(IsColdNoReturnSignature(true, false, None), false)
    }

    @TestCase
    public func marksNothingReturningNoInlineNonForeignFunctionColdAndNoreturn(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("cold_noreturn_signature")
        let function = builder.CreateFunction(
            builder.context.GetFuncTy(ArrayList<Type>(), builder.context.GetNothingType()),
            "throws", packageName: pkg.GetName())
        function.EnableAttr(Attribute.NO_INLINE)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let data = CHIRData(builder.context, pkg)
        let module = CGModule(SubCHIRPackage(1), TestCodeGenContext(data, options, false, DiagnosticEngine()))
        try {
            let rawFunction = module.GetOrInsertCGFunction(function).GetRawFunction()
            @Expect(HasAttributeAtIndex(rawFunction, UInt32.Max, "noreturn"), true)
            @Expect(HasAttributeAtIndex(rawFunction, UInt32.Max, "cold"), true)
        } finally {
            module.Clear()
        }
    }
}
