; RUN: opt -passes=cj-specific-opt -S %s | FileCheck %s
; RUN: opt -cj-fold-self-outer-ti=false -passes=cj-specific-opt -S %s | FileCheck %s --check-prefix=OFF
target triple = "x86_64-unknown-linux-gnu"

@Foo.ti = external global i8

declare ptr @CJ_MCC_GetMethodOuterTI(ptr, ptr, i64) #0
declare extern_weak ptr @weak_placeholder(ptr, ptr, i64) #0

; Direct self-query with guaranteed non-undef/non-poison noundef param folds to %t.
; CHECK-LABEL: define ptr @fold_self_param(
; CHECK-NOT: @CJ_MCC_GetMethodOuterTI
; CHECK: ret ptr %t
; OFF-LABEL: define ptr @fold_self_param(
; OFF: call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 %idx)
define ptr @fold_self_param(ptr noundef %t, i64 %idx) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 %idx)
  ret ptr %r
}

; Direct self-query with a global TypeInfo folds to @Foo.ti.
; CHECK-LABEL: define ptr @fold_self_global(
; CHECK-NOT: @CJ_MCC_GetMethodOuterTI
; CHECK: ret ptr @Foo.ti
define ptr @fold_self_global(i64 %idx) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr @Foo.ti, ptr @Foo.ti, i64 %idx)
  ret ptr %r
}

; Distinct arguments must NOT fold.
; CHECK-LABEL: define ptr @no_fold_diff_args(
; CHECK: %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 %idx)
; CHECK: ret ptr %r
define ptr @no_fold_diff_args(ptr noundef %t, ptr noundef %itf, i64 %idx) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 %idx)
  ret ptr %r
}

; Possibly-undef/poison operand must NOT fold.
; CHECK-LABEL: define ptr @no_fold_maybe_poison(
; CHECK: %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 %idx)
; CHECK: ret ptr %r
define ptr @no_fold_maybe_poison(ptr %t, i64 %idx) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 %idx)
  ret ptr %r
}

; Call with write effects must NOT fold.
; CHECK-LABEL: define ptr @no_fold_write_effect(
; CHECK: %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 0)
; CHECK: ret ptr %r
define ptr @no_fold_write_effect(ptr noundef %t) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 0) #1
  ret ptr %r
}

; Call with operand bundles must NOT fold.
; CHECK-LABEL: define ptr @no_fold_bundle(
; CHECK: %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 0) [ "deopt"() ]
; CHECK: ret ptr %r
define ptr @no_fold_bundle(ptr noundef %t) gc "cangjie" {
  %r = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %t, i64 0) [ "deopt"() ]
  ret ptr %r
}

attributes #0 = { nounwind "cj-runtime" "gc-leaf-function" }
attributes #1 = { memory(argmem: write) }
