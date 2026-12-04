package cjcj::driver

import cjcj::frontend.GlobalOptions as FrontendGlobalOptions
import std.unittest.*
import std.unittest.testmacro.*

@Test
class FinalizedStreamGateTest {
    // CodeGen keeps every split module for the emitter unless the driver opted in, a bitcode
    // consumer is installed and the build is not incremental. A declined plan must not
    // register frontend outputs, or the emitter would register them a second time.
    @TestCase
    func finalizedStreamIsDeclinedOutsideTheDriverStream(): Unit {
        let options = FrontendGlobalOptions()
        @Expect(options.PlanFinalizedBitcode("demo", 2).isNone(), true)
        options.streamFinalizedModules = true
        @Expect(options.PlanFinalizedBitcode("demo", 2).isNone(), true)
        options.bitcodeReady = Some({ _: TempFileInfo => true })
        options.enIncrementalCompilation = true
        @Expect(options.PlanFinalizedBitcode("demo", 2).isNone(), true)
        @Expect(options.frontendOutputFiles.size, 0)
        @Expect(options.FinalizedStreamFailed(), false)
    }
}
