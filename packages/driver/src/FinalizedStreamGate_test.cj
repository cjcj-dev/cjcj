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

        // A multi-package build is declined like the emitter declines it, and stays declined
        // for the later packages of the same invocation.
        let multiPackage = FrontendGlobalOptions()
        multiPackage.streamFinalizedModules = true
        multiPackage.bitcodeReady = Some({ _: TempFileInfo => true })
        multiPackage.finalizedStreamSinglePackage = Some({ => false })
        @Expect(multiPackage.PlanFinalizedBitcode("demo", 2).isNone(), true)
        @Expect(multiPackage.streamFinalizedModules, false)
        @Expect(multiPackage.frontendOutputFiles.size, 0)
        @Expect(multiPackage.FinalizedStreamFailed(), false)
    }
}
