package cjcj::basic

// The release version lives in runtime_shim/cjc_runtime_config.c (CJCJ_CANGJIE_VERSION)
// so a version bump only rebuilds that native object instead of every package.
foreign func CjcjCangjieVersion(): CString

public let CANGJIE_VERSION: String = unsafe { CjcjCangjieVersion().toString() }

@When[arch == "x86_64" && os == "Linux"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: x86_64-unknown-linux-gnu"
@When[arch == "aarch64" && os == "Linux"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: aarch64-unknown-linux-gnu"
@When[arch == "x86_64" && os == "macOS"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: x86_64-apple-darwin"
@When[arch == "aarch64" && os == "macOS"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: aarch64-apple-darwin"
@When[arch == "x86_64" && os == "Windows"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: x86_64-w64-mingw32"
@When[arch == "aarch64" && os == "Windows"]
private let VERSION_TAIL: String = " (cjnative)\nTarget: aarch64-w64-mingw32"
@When[(arch != "x86_64" && arch != "aarch64") || (os != "Linux" && os != "macOS" && os != "Windows")]
private let VERSION_TAIL: String = " (cjnative)\nTarget: unknown-unknown-unknown"

public let CANGJIE_COMPILER_VERSION: String = "Cangjie Compiler: " + CANGJIE_VERSION +
    VERSION_TAIL

public func PrintVersion(): Unit {
    Println(value: CANGJIE_COMPILER_VERSION)
}
