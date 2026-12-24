package cjcj::driver

import cjcj::option.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ToolOptionsAvxUnlockTest {
    @TestCase
    func x86TargetCpuDoesNotDisableAvx(): Unit {
        for (cpu in ["native", "skylake", "x86-64-v3", "generic"]) {
            let opts = DriverOptions()
            opts.target.arch = ArchType.X86_64
            opts.target.os = OSType.LINUX
            opts.target.env = EnvironmentType.GNU
            opts.targetCPU = Some(cpu)
            let args = ArrayList<String>()
            LLCSetOptions({ arg => args.add(arg) }, opts)
            @Expect(args.contains("-mcpu=" + cpu))
            @Expect(!args.contains("-mattr=-avx"))
            @Expect(!args.any({ arg => arg.contains("-avx") }))
        }
    }

    @TestCase
    func x86WindowsAndMacosTargetCpuDoNotDisableAvx(): Unit {
        let winOpts = DriverOptions()
        winOpts.target.arch = ArchType.X86_64
        winOpts.target.os = OSType.WINDOWS
        winOpts.target.env = EnvironmentType.GNU
        winOpts.targetCPU = Some("skylake")
        let winArgs = ArrayList<String>()
        LLCSetOptions({ arg => winArgs.add(arg) }, winOpts)
        @Expect(winArgs.contains("-mcpu=skylake"))
        @Expect(!winArgs.contains("-mattr=-avx"))

        let macOpts = DriverOptions()
        macOpts.target.arch = ArchType.X86_64
        macOpts.target.os = OSType.DARWIN
        macOpts.targetCPU = Some("native")
        let macArgs = ArrayList<String>()
        LLCSetOptions({ arg => macArgs.add(arg) }, macOpts)
        @Expect(macArgs.contains("-mcpu=native"))
        @Expect(!macArgs.contains("-mattr=-avx"))
    }

    @TestCase
    func hwasanMattrStillEmittedWithoutAvxOverride(): Unit {
        let opts = DriverOptions()
        opts.target.arch = ArchType.X86_64
        opts.sanitizerType = SanitizerType.HWADDRESS
        opts.targetCPU = Some("skylake")
        let args = ArrayList<String>()
        LLCSetOptions({ arg => args.add(arg) }, opts)
        @Expect(args.contains("-mcpu=skylake"))
        @Expect(args.contains("-mattr=+tagged-globals"))
        @Expect(!args.contains("-mattr=-avx"))
    }

    @TestCase
    func externalOptGetsTheSelectedCpu(): Unit {
        let opts = DriverOptions()
        opts.target.arch = ArchType.X86_64
        for ((cpu, expected) in [("skylake", ["-mcpu=skylake"]), ("native", ["-mcpu=native"]),
            ("generic", Array<String>()), ("", Array<String>())]) {
            opts.targetCPU = Some(cpu)
            let args = ArrayList<String>()
            OPTSetTargetCPUOptions({ arg => args.add(arg) }, opts)
            @Expect(args.toArray(), expected)
        }
        opts.targetCPU = None
        let args = ArrayList<String>()
        OPTSetTargetCPUOptions({ arg => args.add(arg) }, opts)
        @Expect(args.size, 0)
    }
}
