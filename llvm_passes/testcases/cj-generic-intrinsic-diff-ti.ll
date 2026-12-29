; RUN: opt -passes='verify,function(cj-generic-intrinsic-opt),verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

declare ptr @CJ_MCC_GetOrCreateTypeInfo(ptr, i32, ptr)
declare void @llvm.cj.assign.generic(ptr addrspace(1), ptr addrspace(1), ptr)

; Distinct TypeTemplate arguments must NOT be merged.
; CHECK-LABEL: define ptr @diff_ti(
; CHECK: %t1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %A, i32 0, ptr null)
; CHECK: %t2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %B, i32 0, ptr null)
; CHECK: call void @llvm.cj.assign.generic(ptr addrspace(1) %middle, ptr addrspace(1) %src, ptr %t1)
; CHECK: call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %middle, ptr %t2)
; CHECK: ret ptr %t2
define ptr @diff_ti(ptr %A, ptr %B, ptr addrspace(1) noalias %src, ptr addrspace(1) noalias %middle, ptr addrspace(1) noalias %dst) gc "cangjie" {
  %t1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %A, i32 0, ptr null)
  %t2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %B, i32 0, ptr null)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %middle, ptr addrspace(1) %src, ptr %t1)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %middle, ptr %t2)
  ret ptr %t2
}

; Identical TypeTemplate arguments with 0 type args CAN be merged.
; CHECK-LABEL: define ptr @same_ti(
; CHECK: %t1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %A, i32 0, ptr null)
; CHECK-NOT: @CJ_MCC_GetOrCreateTypeInfo
; CHECK: ret ptr %t1
define ptr @same_ti(ptr %A, ptr addrspace(1) noalias %src, ptr addrspace(1) noalias %middle, ptr addrspace(1) noalias %dst) gc "cangjie" {
  %t1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %A, i32 0, ptr null)
  %t2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr %A, i32 0, ptr null)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %middle, ptr addrspace(1) %src, ptr %t1)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %middle, ptr %t2)
  ret ptr %t2
}
