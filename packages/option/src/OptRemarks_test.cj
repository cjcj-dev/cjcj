package cjcj::option

import std.unittest.*
import std.unittest.testmacro.*

@Test
class OptRemarksOptionTest {
    @TestCase
    func bareFlagPreservesInputAndFormatAloneDoesNotEnable(): Unit {
        let input = "packages/option/testdata/main.cj"
        for (flag in ["--opt-remarks", "--opt-remarks-format=json"]) {
            let args = ArgList()
            @Assert(CreateOptionTable().ParseArgs(["cjc", flag, input], args))
            let opts = GlobalOptions()
            @Assert(opts.ParseFromArgs(args))
            @Expect(opts.enableOptRemarks, flag == "--opt-remarks")
            @Expect(opts.optRemarksPath, "")
            @Expect(opts.GenerateFrontendOptions(), [flag, input])
        }
    }

    @TestCase
    func formatBeforePathAndFrontendMode(): Unit {
        let args = ArgList()
        @Assert(CreateOptionTable(frontendMode: true).ParseArgs(["cjc-frontend", "--opt-remarks-format=text",
            "--opt-remarks=out/remarks.txt", "packages/option/testdata/main.cj"], args))
        let opts = GlobalOptions()
        @Assert(opts.ParseFromArgs(args))
        let copy = GlobalOptions(opts)
        @Expect(copy.enableOptRemarks)
        @Expect(copy.optRemarksPath, "out/remarks.txt")
        @Expect(copy.optRemarksFormat, "text")
    }

    @TestCase
    func invalidOrMissingFormatIsRejected(): Unit {
        @Expect(!CreateOptionTable().ParseArgs(["cjc", "--opt-remarks-format=yaml"], ArgList()))
        @Expect(!CreateOptionTable().ParseArgs(["cjc", "--opt-remarks-format"], ArgList()))
    }
}
