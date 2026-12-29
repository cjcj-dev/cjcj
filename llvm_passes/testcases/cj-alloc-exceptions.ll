; RUN: opt -passes='cj-fill-metadata,function(instcombine),verify' -S %s | FileCheck %s
;
; Even a dead allocation can throw OutOfMemoryError or a size exception.
; Array slow paths carry poison for the precomputed byte size.

target triple = "x86_64-unknown-linux-gnu"

@Array.ti = external global i8

declare ptr addrspace(1) @CJ_MCC_NewArray64(ptr, i64, i64)
declare ptr addrspace(1) @CJ_MCC_NewArray(ptr, i64, i64)
declare ptr addrspace(1) @CJ_MCC_NewObjArray(ptr, i64, i64)
declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

; CHECK-LABEL: @dead_allocations(
; CHECK: call {{.*}}@CJ_MCC_NewArray64(ptr {{(nonnull )?}}@Array.ti, i64 1099511627776, i64 poison)
; CHECK: call {{.*}}@CJ_MCC_NewArray(ptr {{(nonnull )?}}@Array.ti, i64 %n, i64 poison)
; CHECK: call {{.*}}@CJ_MCC_NewObjArray(ptr {{(nonnull )?}}@Array.ti, i64 -1, i64 poison)
; CHECK: call {{.*}}@CJ_MCC_NewObject(ptr %ti, i32 %bytes)
; CHECK: ret void
define void @dead_allocations(i64 %n, ptr %ti, i32 %bytes) gc "cangjie" {
  %huge = call ptr addrspace(1) @CJ_MCC_NewArray64(ptr @Array.ti, i64 1099511627776, i64 poison)
  %variable = call ptr addrspace(1) @CJ_MCC_NewArray(ptr @Array.ti, i64 %n, i64 poison)
  %negative = call ptr addrspace(1) @CJ_MCC_NewObjArray(ptr @Array.ti, i64 -1, i64 poison)
  %object = call ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 %bytes)
  ret void
}
