; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s
; RUN: opt -passes=cj-runtime-lowering --cangjie-lto -S < %s | FileCheck %s
; RUN: opt -passes=cj-runtime-lowering -enable-cj-vtable-outer-ti-fastpath=false -S < %s | FileCheck %s --check-prefix=DISABLED

; Paired class vtable lookup + CJ_MCC_GetMethodOuterTI with identical
; (ti, introTI, funcOffset) lowers to an inline fast path reading the concrete
; ExtensionData's appended outer-TI slot with a cold fallback to
; CJ_MCC_GetMethodOuterTI.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

declare ptr @llvm.cj.get.vtable.func(ptr, i64, i64, ptr)
declare ptr @CJ_MCC_GetMethodOuterTI(ptr, ptr, i64) #0

; CHECK-LABEL: define ptr @paired_class_vcall(
; CHECK: call void @CJ_MCC_UpdateVMT(ptr %ti, ptr %intro, ptr %[[ED:.*]])
; CHECK: %[[FT:.*]] = load ptr, ptr {{.*}}, !invariant.load
; CHECK: %ed.argnum = load i32, ptr %[[ED]]
; CHECK: %ed.word = load atomic i32, ptr {{.*}} acquire, align 4
; CHECK: icmp eq i32 %ed.argnum, 0
; CHECK: and i32 %ed.word, 256
; CHECK: lshr i32 %ed.word, 16
; CHECK: br i1 {{.*}}, label %vtable.outer.load, label %vtable.outer.slow
; CHECK: vtable.outer.load:
; CHECK: %ed.outer = load ptr, ptr
; CHECK: br i1 {{.*}}, label %vtable.outer.hit, label %vtable.outer.slow
; CHECK: vtable.outer.hit:
; CHECK: %vtable.outer = select i1 {{.*}}, ptr %ti, ptr %ed.outer
; CHECK: vtable.outer.slow:
; CHECK: call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 2)
; CHECK: vtable.outer.join:
; CHECK: %outer.ti = phi ptr [ %{{.*}}, %vtable.outer.slow ], [ %vtable.outer, %vtable.outer.hit ]

; DISABLED-LABEL: define ptr @paired_class_vcall(
; DISABLED-NOT: vtable.outer.load
; DISABLED: call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 2)
define ptr @paired_class_vcall(ptr %ti, ptr %intro) {
  %f = call ptr @llvm.cj.get.vtable.func(ptr %ti, i64 1, i64 2, ptr %intro)
  %o = call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 2)
  ret ptr %o
}

; CHECK-LABEL: define ptr @mismatched_index(
; CHECK-NOT: vtable.outer.load
; CHECK: call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 3)
define ptr @mismatched_index(ptr %ti, ptr %intro) {
  %f = call ptr @llvm.cj.get.vtable.func(ptr %ti, i64 1, i64 2, ptr %intro)
  %o = call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 3)
  ret ptr %o
}

; CHECK-LABEL: define ptr @optsize_skipped(
; CHECK-NOT: vtable.outer.load
; CHECK: call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 2)
define ptr @optsize_skipped(ptr %ti, ptr %intro) optsize {
  %f = call ptr @llvm.cj.get.vtable.func(ptr %ti, i64 1, i64 2, ptr %intro)
  %o = call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %intro, i64 2)
  ret ptr %o
}

attributes #0 = { nounwind "cj-runtime" "gc-leaf-function" }

!llvm.module.flags = !{!0}
!0 = !{i32 1, !"CJ.NativeRuntimeABI", i32 1}
