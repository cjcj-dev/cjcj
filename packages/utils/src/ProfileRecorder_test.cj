package cjcj::utils

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ProfileRecorderTest {
    @TestCase
    func residentMemoryUsesHostPageSize(): Unit {
        @Expect(residentMiB(1024, 4096) == 4.0)
        @Expect(residentMiB(1024, 16384) == 16.0)
        @Expect(residentMiB(1, 16384) == 0.015625)
    }

    @TestCase
    func escapesAllProfileKeys(): Unit {
        let timer = UserTimer.Instance()
        let memory = UserMemoryUsage.Instance()
        let code = UserCodeInfo.Instance()
        let timerEnabled = timer.IsEnable()
        let memoryEnabled = memory.IsEnable()
        let codeEnabled = code.IsEnable()
        try {
            ProfileRecorder.Enable(true)
            ProfileRecorder.RecordCodeInfo("a\"b", 1)
            let title = "é\"\\"
            let subtitle = "phase\n\u{1b}"
            ProfileRecorder.Start(title, subtitle)
            ProfileRecorder.Stop(title, subtitle)
            @Expect(code.GetResult().contains(#""a\"b": 1"#))
            for (json in [timer.GetResult(), memory.GetResult()]) {
                @Expect(json.contains(#""é\"\\": {"#))
                @Expect(json.contains(#""phase\n\u001B": "#))
            }
        } finally {
            timer.Enable(timerEnabled)
            memory.Enable(memoryEnabled)
            code.Enable(codeEnabled)
        }
    }
}
