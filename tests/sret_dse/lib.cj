package dep
public interface Read<T> {
    static func read(v: Int64): T
}
extend Int64 <: Read<Int64> {
    public static func read(v: Int64): Int64 { v }
}
extend<T> Option<T> <: Read<Option<T>> where T <: Read<T> {
    public static func read(v: Int64): Option<T> {
        if (v == 0) { return None }
        return T.read(v)
    }
}

// The Option<T> result is a runtime-sized object. T.read returns a managed pointer in a native slot.
// LIB: %CJ.DynamicResult = type opaque
// LIB-LABEL: define void @_CN3depXNNat6OptionIG_E4readHl(ptr addrspace(1) noalias writable sret(%CJ.DynamicResult) %0,
// LIB: call void %{{.*}}(ptr noalias writable sret(ptr addrspace(1))
// LIB: call void @llvm.cj.gcwrite.generic(ptr addrspace(1) %0,
// LIB: store i1 false

// The tag store must not kill the payload on the non-reference path.
// Direct runtime lowering can already have resolved the write barrier.
// OPT-LABEL: define void @_CN3depXNNat6OptionIG_E4readHl(
// OPT-NOT: }
// OPT: call {{(void @llvm\.cj\.gcwrite\.generic|i64 @_CN12rt_zgc_cycle16zMccWriteGenericHmmmm)}}(
// OPT-NOT: }
// OPT: store i1 false

// VERIFY: module function rule
// VERIFY-NOT: sret must
// VERIFY-NOT: Struct barrier
// VERIFY-NOT: Array copy
