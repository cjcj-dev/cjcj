package cjcj::driver

import cjcj::frontend.GlobalOptions as FrontendGlobalOptions
import cjcj::option.InProcessBackendConfig
import std.unittest.*
import std.unittest.testmacro.*

@Test
class FinalizedStreamGateTest {
    // CodeGen streams finalized modules only when in-process backend object emission is
    // configured and an objectReady consumer is installed. A declined plan must never
    // register frontend outputs, so batch bitcode emission registers them cleanly once.
    @TestCase
    func finalizedStreamIsDeclinedWithoutInProcessConfigAndConsumer(): Unit {
        let options = FrontendGlobalOptions()
        @Expect(options.PlanFinalizedBitcode("demo", 2).isNone(), true)
        options.inProcessBackendConfig = Some(InProcessBackendConfig())
        @Expect(options.PlanFinalizedBitcode("demo", 2).isNone(), true)
        @Expect(options.frontendOutputFiles.size, 0)
        @Expect(options.FinalizedStreamFailed(), false)

        let noConfig = FrontendGlobalOptions()
        noConfig.objectReady = Some({ _: TempFileInfo => true })
        @Expect(noConfig.PlanFinalizedBitcode("demo", 2).isNone(), true)
        @Expect(noConfig.frontendOutputFiles.size, 0)
        @Expect(noConfig.FinalizedStreamFailed(), false)
    }
}
