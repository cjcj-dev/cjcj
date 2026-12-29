; RUN: opt -passes='verify,cj-runtime-lowering,verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Record = type { ptr addrspace(1), i64, i64 }
%Layout = type { i64, [0 x %Record] }
%Small = type { i64, [0 x { i64, i64 }] }
%EmptyLayout = type { i64, [0 x {}] }

@Record.ti = global %TypeInfo { ptr null, i8 22, i8 1, i16 3, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@Array.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @Record.ti, ptr null, ptr null, ptr null }, !RelatedType !0 #0
@Mismatch.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 16, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @Record.ti, ptr null, ptr null, ptr null }, !RelatedType !1 #0
@Empty.ti = global %TypeInfo { ptr null, i8 22, i8 1, i16 0, i32 0, ptr null, i32 0, i8 1, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@EmptyArray.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 0, ptr null, i32 0, i8 1, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @Empty.ti, ptr null, ptr null, ptr null }, !RelatedType !2 #0

declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)

; Negative constant length on a zero-sized element array must take the slow path.
; CHECK-LABEL: define ptr addrspace(1) @negative_empty(
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @EmptyArray.ti, i64 -1, i64 poison)
; CHECK-NOT: !fast_new_array
define ptr addrspace(1) @negative_empty() gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @EmptyArray.ti, i64 -1, i64 0)
  ret ptr addrspace(1) %a
}

; Mismatched component stride on a constant-length record array must take the slow path.
; CHECK-LABEL: define ptr addrspace(1) @wrong_stride_const(
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @Mismatch.ti, i64 3, i64 poison)
; CHECK-NOT: !fast_new_array
define ptr addrspace(1) @wrong_stride_const() gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Mismatch.ti, i64 3, i64 16)
  ret ptr addrspace(1) %a
}

; Valid constant length with matching proven stride takes the fast path.
; CHECK-LABEL: define ptr addrspace(1) @valid_const_record(
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @Array.ti, i64 3, i64 88){{.*}}!fast_new_array
define ptr addrspace(1) @valid_const_record() gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Array.ti, i64 3, i64 24)
  ret ptr addrspace(1) %a
}

; Non-negative constant length on a proven zero-sized element array takes the fast path.
; CHECK-LABEL: define ptr addrspace(1) @valid_const_empty(
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @EmptyArray.ti, i64 3, i64 16){{.*}}!fast_new_array
define ptr addrspace(1) @valid_const_empty() gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @EmptyArray.ti, i64 3, i64 0)
  ret ptr addrspace(1) %a
}

attributes #0 = { "CFileKlass" "NotModifiableClass" }
!0 = !{%Layout undef}
!1 = !{%Small undef}
!2 = !{%EmptyLayout undef}
