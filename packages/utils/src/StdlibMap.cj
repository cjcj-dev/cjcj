package cjcj::utils

import std.collection.*

public let GET_COMMAND_LINE_ARGS: String = "getCommandLineArgs"
public let MODULE_SPLIT: String = "/"

public let STANDARD_LIBS: HashMap<String, String> = StandardLibMap()

public func StandardLibName(fullPackageName: String): Option<String> {
    STANDARD_LIBS.get(fullPackageName)
}

public func StandardLibMap(): HashMap<String, String> {
    let values = HashMap<String, String>()
    values.add("std.core", "core")
    values.add("std.binary", "binary")
    values.add("std.io", "io")
    values.add("std.math", "math")
    values.add("std.overflow", "overflow")
    values.add("std.runtime", "runtime")
    values.add("std.convert", "convert")
    values.add("std.random", "random")
    values.add("std.collection", "collection")
    values.add("std.unicode", "unicode")
    values.add("std.sort", "sort")
    values.add("std.argopt", "argopt")
    values.add("std.ast", "ast")
    values.add("std.interop", "interop")
    values.add("std.interop.arkts", "interop.arkts")
    values.add("std.time", "time")
    values.add("std.sync", "sync")
    values.add("std.collection.concurrent", "collection.concurrent")
    values.add("std.concurrent", "concurrent")
    values.add("std.net", "net")
    values.add("std.regex", "regex")
    values.add("std.unittest.common", "unittest.common")
    values.add("std.unittest.prop_test", "unittest.prop_test")
    values.add("std.unittest.diff", "unittest.diff")
    values.add("std.math.numeric", "math.numeric")
    values.add("std.fs", "fs")
    values.add("std.unittest.mock.internal", "unittest.mock.internal")
    values.add("std.unittest.mock", "unittest.mock")
    values.add("std.reflect", "reflect")
    values.add("std.ref", "ref")
    values.add("std.crypto", "crypto")
    values.add("std.crypto.digest", "crypto.digest")
    values.add("std.crypto.cipher", "crypto.cipher")
    values.add("std.console", "console")
    values.add("std.database", "database")
    values.add("std.database.sql", "database.sql")
    values.add("std.posix", "posix")
    values.add("std.process", "process")
    values.add("std.env", "env")
    values.add("std.objectpool", "objectpool")
    values.add("std.unittest", "unittest")
    values.add("std.deriving.api", "deriving.api")
    values.add("std.deriving.resolve", "deriving.resolve")
    values.add("std.deriving.impl", "deriving.impl")
    values.add("std.deriving.builtins", "deriving.builtins")
    values.add("std.deriving", "deriving")
    values.add("std.unittest.testmacro", "unittest.testmacro")
    values.add("std.unittest.mock.mockmacro", "unittest.mock.mockmacro")
    values.add("std", "std")
    values.add("std.ffi.python", "ffi.python")
    values.add("fuzz.fuzz", "fuzz")
    values
}
