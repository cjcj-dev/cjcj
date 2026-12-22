import dep.*
main() {
    println(Option<Int64>.read(42).getOrThrow())
}

// USE: %CJ.DynamicResult = type opaque
// USE-DAG: call void @_CN3depXNNat6OptionIG_E4readHl(ptr addrspace(1) noalias writable sret(%CJ.DynamicResult)
// USE-DAG: declare void @_CN3depXNNat6OptionIG_E4readHl(ptr addrspace(1) noalias writable sret(%CJ.DynamicResult),
