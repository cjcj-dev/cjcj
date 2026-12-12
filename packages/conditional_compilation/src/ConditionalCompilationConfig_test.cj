package cjcj::conditional_compilation

import cjcj::basic.DiagnosticEngine
import cjcj::option.GlobalOptions
import cjcj::utils.FileUtil
import std.fs.{Directory, remove}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ConditionalCompilationConfigTest {
    @TestCase
    func lspKeepsExpectedNamesAndReportsDuplicateKeysToItsDiagnosticEngine(): Unit {
        let dir = Directory.createTemp(".")
        try {
            let cfg = "cfg.names = [\n \"feature\", # expected\n \"platform\"\n]\n" +
                "feature = \"first#value\"\nfeature = \"second\"\n"
            @Assert(FileUtil.WriteToFile(dir.join("cfg.toml").toString(), cfg))
            let options = GlobalOptions()
            options.enableMacroInLSP = true
            options.passedWhenCfgPaths.add(dir.toString())
            let diag = DiagnosticEngine()
            diag.SetIsEmitter(false)
            let config = ConditionalCompilationConfig(options, diag)
            @Expect(config.checkUnexpectedCfgNames)
            @Expect(config.expectedConditionNames.contains("feature"))
            @Expect(config.expectedConditionNames.contains("platform"))
            @Expect(config.passedCondition.get("feature"), Some("first#value"))
            @Expect(diag.GetErrorCount(), 1u64)
        } finally {
            remove(dir, recursive: true)
        }
    }
}
