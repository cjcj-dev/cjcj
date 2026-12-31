package cjcj::codegen

import cjcj::option.{ArchType, OSType, SplitString}
import cjcj::option.GlobalOptions
import cjcj::utils.StrToLower

private let CPU_GATE_SSE3: UInt64 = 1u64 << 0
private let CPU_GATE_SSSE3: UInt64 = 1u64 << 1
private let CPU_GATE_SSE41: UInt64 = 1u64 << 2
private let CPU_GATE_SSE42: UInt64 = 1u64 << 3
private let CPU_GATE_POPCNT: UInt64 = 1u64 << 4
private let CPU_GATE_CX16: UInt64 = 1u64 << 5
private let CPU_GATE_AVX: UInt64 = 1u64 << 6
private let CPU_GATE_F16C: UInt64 = 1u64 << 7
private let CPU_GATE_FMA: UInt64 = 1u64 << 8
private let CPU_GATE_OSXSAVE: UInt64 = 1u64 << 9
private let CPU_GATE_BMI: UInt64 = 1u64 << 10
private let CPU_GATE_AVX2: UInt64 = 1u64 << 11
private let CPU_GATE_BMI2: UInt64 = 1u64 << 12
private let CPU_GATE_AVX512F: UInt64 = 1u64 << 13
private let CPU_GATE_AVX512BW: UInt64 = 1u64 << 14
private let CPU_GATE_AVX512CD: UInt64 = 1u64 << 15
private let CPU_GATE_AVX512DQ: UInt64 = 1u64 << 16
private let CPU_GATE_AVX512VL: UInt64 = 1u64 << 17
private let CPU_GATE_MOVBE: UInt64 = 1u64 << 18
private let CPU_GATE_LSE: UInt64 = 1u64 << 32

private func CpuGateX86V2(): UInt64 {
    return CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_SSE41 | CPU_GATE_SSE42 |
        CPU_GATE_POPCNT | CPU_GATE_CX16
}

private func CpuGateX86V3(): UInt64 {
    return CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA |
        CPU_GATE_OSXSAVE | CPU_GATE_BMI | CPU_GATE_AVX2 | CPU_GATE_BMI2 | CPU_GATE_MOVBE
}

private func CpuGateX86V4(): UInt64 {
    return CpuGateX86V3() | CPU_GATE_AVX512F | CPU_GATE_AVX512BW | CPU_GATE_AVX512CD |
        CPU_GATE_AVX512DQ | CPU_GATE_AVX512VL
}

// Feature bits LLVM 23 enables for each x86-64 -mcpu name. Names without gated features need no entry.
private func CpuGateX86Cpu(cpu: String): UInt64 {
    return match (cpu) {
        case "athlon64-sse3" | "k8-sse3" | "opteron-sse3" => CPU_GATE_SSE3
        case "nocona" => CPU_GATE_SSE3 | CPU_GATE_CX16
        case "amdfam10" | "barcelona" => CPU_GATE_SSE3 | CPU_GATE_POPCNT | CPU_GATE_CX16
        case "core2" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_CX16
        case "atom" | "bonnell" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_CX16 | CPU_GATE_MOVBE
        case "btver1" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_POPCNT | CPU_GATE_CX16
        case "penryn" => CPU_GATE_SSE3 | CPU_GATE_SSSE3 | CPU_GATE_SSE41 | CPU_GATE_CX16
        case "corei7" | "nehalem" | "westmere" | "x86-64-v2" => CpuGateX86V2()
        case "silvermont" | "slm" => CpuGateX86V2() | CPU_GATE_MOVBE
        case "goldmont" | "goldmont-plus" | "tremont" => CpuGateX86V2() | CPU_GATE_OSXSAVE | CPU_GATE_MOVBE
        case "bdver1" | "corei7-avx" | "sandybridge" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_OSXSAVE
        case "core-avx-i" | "ivybridge" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_OSXSAVE
        case "bdver2" | "bdver3" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA |
            CPU_GATE_OSXSAVE | CPU_GATE_BMI
        case "btver2" => CpuGateX86V2() | CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_OSXSAVE | CPU_GATE_BMI |
            CPU_GATE_MOVBE
        case "alderlake" | "arrowlake" | "arrowlake-s" | "bdver4" | "broadwell" | "c86-4g-m4" | "c86-4g-m6" |
            "clearwaterforest" | "core-avx2" | "gracemont" | "grandridge" | "haswell" | "lunarlake" |
            "meteorlake" | "pantherlake" | "raptorlake" | "sierraforest" | "skylake" | "wildcatlake" |
            "x86-64-v3" | "znver1" | "znver2" | "znver3" => CpuGateX86V3()
        case "knl" | "knm" => CpuGateX86V3() | CPU_GATE_AVX512F | CPU_GATE_AVX512CD
        case "c86-4g-m7" | "c86-4g-m8" | "cannonlake" | "cascadelake" | "cooperlake" | "diamondrapids" |
            "emeraldrapids" | "graniterapids" | "graniterapids-d" | "icelake-client" | "icelake-server" |
            "novalake" | "rocketlake" | "sapphirerapids" | "skx" | "skylake-avx512" | "tigerlake" |
            "x86-64-v4" | "znver4" | "znver5" | "znver6" => CpuGateX86V4()
        case _ => 0u64
    }
}

private func AddCpuGateFeature(required: UInt64, feature: String): UInt64 {
    return match (feature) {
        case "sse3" => required | CPU_GATE_SSE3
        case "ssse3" => required | CPU_GATE_SSSE3
        case "sse4.1" | "sse4_1" => required | CPU_GATE_SSE41
        case "sse4.2" | "sse4_2" => required | CPU_GATE_SSE42
        case "popcnt" => required | CPU_GATE_POPCNT
        case "cx16" | "cmpxchg16b" => required | CPU_GATE_CX16
        case "avx" => required | CPU_GATE_AVX
        case "f16c" => required | CPU_GATE_F16C
        case "fma" => required | CPU_GATE_FMA
        case "xsave" | "osxsave" => required | CPU_GATE_OSXSAVE
        case "bmi" | "bmi1" => required | CPU_GATE_BMI
        case "avx2" => required | CPU_GATE_AVX2
        case "bmi2" => required | CPU_GATE_BMI2
        case "avx512f" => required | CPU_GATE_AVX512F
        case "avx512bw" => required | CPU_GATE_AVX512BW
        case "avx512cd" => required | CPU_GATE_AVX512CD
        case "avx512dq" => required | CPU_GATE_AVX512DQ
        case "avx512vl" => required | CPU_GATE_AVX512VL
        case "movbe" => required | CPU_GATE_MOVBE
        case "lse" | "atomics" => required | CPU_GATE_LSE
        case _ => required
    }
}

// Disabling a feature in LLVM also disables every feature that implies it.
private func RemoveCpuGateFeature(required: UInt64, feature: String): UInt64 {
    let avx512 = CPU_GATE_AVX512F | CPU_GATE_AVX512BW | CPU_GATE_AVX512CD | CPU_GATE_AVX512DQ | CPU_GATE_AVX512VL
    let avx = CPU_GATE_AVX | CPU_GATE_F16C | CPU_GATE_FMA | CPU_GATE_AVX2 | avx512
    let sse42 = CPU_GATE_SSE42 | avx
    let sse41 = CPU_GATE_SSE41 | sse42
    let ssse3 = CPU_GATE_SSSE3 | sse41
    let removed = match (feature) {
        case "sse" | "sse2" | "sse3" => CPU_GATE_SSE3 | ssse3
        case "ssse3" => ssse3
        case "sse4.1" | "sse4_1" => sse41
        case "sse4.2" | "sse4_2" => sse42
        case "avx" => avx
        case "f16c" => CPU_GATE_F16C | avx512
        case "fma" => CPU_GATE_FMA | avx512
        case "avx2" => CPU_GATE_AVX2 | avx512
        case "avx512f" => avx512
        case _ => AddCpuGateFeature(0u64, feature)
    }
    return required & !removed
}

public func GetCpuGateRequirements(options: GlobalOptions): UInt64 {
    if (options.target.os != OSType.LINUX ||
        (options.target.arch != ArchType.X86_64 && options.target.arch != ArchType.AARCH64)) {
        return 0u64
    }
    var required = 0u64
    if (options.target.arch == ArchType.X86_64) {
        if (let Some(cpu) <- options.targetCPU) {
            required = CpuGateX86Cpu(cpu)
        }
    }
    if (let Some(features) <- options.targetFeatures) {
        for (rawFeature in SplitString(features, ",")) {
            let feature = rawFeature.trimAscii()
            if (feature.isEmpty()) { continue }
            let name = StrToLower(feature[1..])
            if (feature[0] == b'+') {
                required = AddCpuGateFeature(required, name)
            } else if (feature[0] == b'-') {
                required = RemoveCpuGateFeature(required, name)
            }
        }
    }
    return required
}
