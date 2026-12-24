; RUN: opt -passes=cj-exception-tail-outline -S %s | FileCheck %s
; The helper is a managed frame, so it carries the attributes codegen puts on every
; Cangjie function.
; Parameter facts inferred by LLVM 23 do not block outlining. ABI attributes do.
target triple = "x86_64-unknown-linux-gnu"

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @CJ_MCC_ThrowException(ptr addrspace(1))
declare void @inferred(ptr addrspace(1) captures(none) initializes((8, 16)))
declare void @abi(ptr addrspace(1) inreg)

define void @outlined(ptr %ti) gc "cangjie" {
; CHECK-LABEL: define void @outlined(
; CHECK-NOT: @CJ_MCC_NewObject
; CHECK: call void @"__cj$exception_tail_helper_args0_alloc_noalias"(ptr %ti, i32 24, ptr @inferred)
; CHECK-NEXT: unreachable
  %e = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 24)
  call void @inferred(ptr addrspace(1) %e)
  call void @CJ_MCC_ThrowException(ptr addrspace(1) %e)
  unreachable
}

define void @kept(ptr %ti) gc "cangjie" {
; CHECK-LABEL: define void @kept(
; CHECK: call {{.*}}@CJ_MCC_NewObject(
; CHECK: call void @abi(ptr addrspace(1) inreg %e)
; CHECK: call void @CJ_MCC_ThrowException(
  %e = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 24)
  call void @abi(ptr addrspace(1) inreg %e)
  call void @CJ_MCC_ThrowException(ptr addrspace(1) %e)
  unreachable
}

; CHECK: define internal void @"__cj$exception_tail_helper_args0_alloc_noalias"({{.*}} [[HELPER:#[0-9]+]] gc "cangjie"
; CHECK: attributes [[HELPER]] = { {{.*}}"frame-pointer"="all"{{.*}}"no-realign-stack"{{.*}} }
