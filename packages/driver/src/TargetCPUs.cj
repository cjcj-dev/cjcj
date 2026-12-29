package cjcj::driver

// LLVM 23 llc -mtriple=<arch> -mcpu=help, excluding alternate underscore spellings.
public let X86_64_TARGET_CPUS: Array<String> = [
    "alderlake", "amdfam10", "arrowlake", "arrowlake-s", "athlon", "athlon-4", "athlon-fx", "athlon-mp",
    "athlon-tbird", "athlon-xp", "athlon64", "athlon64-sse3", "atom", "barcelona", "bdver1", "bdver2", "bdver3",
    "bdver4", "bonnell", "broadwell", "btver1", "btver2", "c3", "c3-2", "c86-4g-m4", "c86-4g-m6", "c86-4g-m7",
    "c86-4g-m8", "cannonlake", "cascadelake", "clearwaterforest", "cooperlake", "core-avx-i", "core-avx2",
    "core2", "corei7", "corei7-avx", "diamondrapids", "emeraldrapids", "generic", "geode", "goldmont",
    "goldmont-plus", "gracemont", "grandridge", "graniterapids", "graniterapids-d", "haswell", "i386", "i486",
    "i586", "i686", "icelake-client", "icelake-server", "ivybridge", "k6", "k6-2", "k6-3", "k8", "k8-sse3", "knl",
    "knm", "lakemont", "lunarlake", "meteorlake", "nehalem", "nocona", "novalake", "opteron", "opteron-sse3",
    "pantherlake", "penryn", "pentium", "pentium-m", "pentium-mmx", "pentium2", "pentium3", "pentium3m",
    "pentium4", "pentium4m", "pentiumpro", "prescott", "raptorlake", "rocketlake", "sandybridge",
    "sapphirerapids", "sierraforest", "silvermont", "skx", "skylake", "skylake-avx512", "slm", "tigerlake",
    "tremont", "westmere", "wildcatlake", "winchip-c6", "winchip2", "x86-64", "x86-64-v2", "x86-64-v3",
    "x86-64-v4", "yonah", "znver1", "znver2", "znver3", "znver4", "znver5", "znver6"
]

public let AARCH64_TARGET_CPUS: Array<String> = [
    "a64fx", "ampere1", "ampere1a", "ampere1b", "ampere1c", "apple-a10", "apple-a11", "apple-a12", "apple-a13",
    "apple-a14", "apple-a15", "apple-a16", "apple-a17", "apple-a18", "apple-a19", "apple-a7", "apple-a8",
    "apple-a9", "apple-latest", "apple-m1", "apple-m2", "apple-m3", "apple-m4", "apple-m5", "apple-s10",
    "apple-s4", "apple-s5", "apple-s6", "apple-s7", "apple-s8", "apple-s9", "armagicpu", "c1-nano", "c1-premium",
    "c1-pro", "c1-ultra", "carmel", "cobalt-100", "cortex-a320", "cortex-a34", "cortex-a35", "cortex-a510",
    "cortex-a520", "cortex-a520ae", "cortex-a53", "cortex-a55", "cortex-a57", "cortex-a65", "cortex-a65ae",
    "cortex-a710", "cortex-a715", "cortex-a72", "cortex-a720", "cortex-a720ae", "cortex-a725", "cortex-a73",
    "cortex-a75", "cortex-a76", "cortex-a76ae", "cortex-a77", "cortex-a78", "cortex-a78ae", "cortex-a78c",
    "cortex-r82", "cortex-r82ae", "cortex-x1", "cortex-x1c", "cortex-x2", "cortex-x3", "cortex-x4", "cortex-x925",
    "cyclone", "exynos-m3", "exynos-m4", "exynos-m5", "falkor", "fujitsu-monaka", "gb10", "generic", "grace",
    "hip12", "kryo", "neoverse-512tvb", "neoverse-e1", "neoverse-n1", "neoverse-n2", "neoverse-n3", "neoverse-v1",
    "neoverse-v2", "neoverse-v3", "neoverse-v3ae", "olympus", "oryon-1", "rigel", "saphira", "thunderx",
    "thunderx2t99", "thunderx3t110", "thunderxt81", "thunderxt83", "thunderxt88", "tsv110"
]
