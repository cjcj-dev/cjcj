package cjcj::codegen

import cjcj::option.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CpuGateRequirementsTest {
    @TestCase
    func BaselineTargetHasNoGateRequirements(): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.targetCPU = Some("generic")
        @Expect(GetCpuGateRequirements(options), 0u64)
    }

    @TestCase
    func X86V3AndExplicitFeaturesAreCovered(): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.targetCPU = Some("x86-64-v3")
        options.targetFeatures = Some("+avx512f,-avx512bw,+bmi2")
        let required = GetCpuGateRequirements(options)
        @Expect((required & (1u64 << 11)) != 0u64, true)
        @Expect((required & (1u64 << 12)) != 0u64, true)
        @Expect((required & (1u64 << 13)) != 0u64, true)
        @Expect((required & (1u64 << 14)) == 0u64, true)
    }

    @TestCase
    func NamedModernCpuGetsGateRequirements(): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.targetCPU = Some("skylake")
        @Expect((GetCpuGateRequirements(options) & (1u64 << 11)) != 0u64, true)
    }

    @TestCase
    func ArmLseFeatureIsCovered(): Unit {
        let options = GlobalOptions()
        options.target.arch = ArchType.AARCH64
        options.target.os = OSType.LINUX
        options.targetFeatures = Some("+lse")
        @Expect(GetCpuGateRequirements(options), 1u64 << 32)
    }

    private func X86Gate(cpu: String, features: String): UInt64 {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.targetCPU = Some(cpu)
        if (!features.isEmpty()) { options.targetFeatures = Some(features) }
        return GetCpuGateRequirements(options)
    }

    @TestCase
    func NamedCpusRequireTheirOwnFeatures(): Unit {
        @Expect((X86Gate("znver4", "") & (1u64 << 13)) != 0u64)
        let sandybridge = X86Gate("sandybridge", "")
        @Expect((sandybridge & (1u64 << 6)) != 0u64)
        @Expect((sandybridge & (1u64 << 11)) == 0u64)
    }

    @TestCase
    func FeaturesApplyInOrderAndCanBeDisabled(): Unit {
        @Expect(X86Gate("generic", "+avx2,-avx2") & (1u64 << 11), 0u64)
        @Expect((X86Gate("generic", "-avx2,+avx2") & (1u64 << 11)) != 0u64)
        let v3 = X86Gate("x86-64-v3", "-avx")
        @Expect(v3 & ((1u64 << 6) | (1u64 << 11)), 0u64)
        @Expect(v3 != 0u64)
    }
}
