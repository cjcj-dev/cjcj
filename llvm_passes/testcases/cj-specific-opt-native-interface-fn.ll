; RUN: opt -passes='cj-specific-opt,place-safepoints,verify' -S %s | FileCheck %s
; The runtime calls these functions without a managed frame, so they must have
; neither a stack check nor a poll. cj_fast_call also disables the return poll
; that code generation would add.
target triple = "x86_64-unknown-linux-gnu"

declare ptr @runtime_type_info(i32, ptr)

; CHECK-LABEL: define private ptr @interface_fn(
; CHECK-SAME: [[NATIVE:#[0-9]+]]
; CHECK-NOT: CJ_MCC_StackCheck
; CHECK-NOT: CJ_MCC_HandleSafepoint
; CHECK: ret ptr
define private ptr @interface_fn(i32 %n, ptr %args) #0 gc "cangjie" {
  %buffer = alloca [1024 x i64], align 8
  %ti = call ptr @runtime_type_info(i32 %n, ptr %buffer)
  ret ptr %ti
}

; CHECK-LABEL: define ptr @ordinary_fn(
; CHECK: @CJ_MCC_StackCheck
define ptr @ordinary_fn(i32 %n, ptr %args) gc "cangjie" {
  %buffer = alloca [1024 x i64], align 8
  %ti = call ptr @runtime_type_info(i32 %n, ptr %buffer)
  ret ptr %ti
}

@keep = global ptr @interface_fn
; CHECK: attributes [[NATIVE]] = { "cj_fast_call" "native-interface-fn" }
attributes #0 = { "native-interface-fn" }
