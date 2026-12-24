; RUN: opt -passes='cj-specific-opt<O2>' -S %s | FileCheck %s
; Intrinsics that expand inline must not hide a leaf function. A managed
; @NoHeapAlloc @FastNative body relies on this proof: codegen no longer asserts it.
target triple = "x86_64-unknown-linux-gnu"

declare i64 @llvm.umin.i64(i64, i64)
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
declare void @may_gc() gc "cangjie"

; CHECK-LABEL: define i64 @leaf(
; CHECK-SAME: [[LEAF:#[0-9]+]]
define i64 @leaf(i64 %a, i64 %b) gc "cangjie" {
  %slot = alloca i64, align 8
  call void @llvm.lifetime.start.p0(ptr %slot)
  store i64 %a, ptr %slot, align 8
  %m = call i64 @llvm.umin.i64(i64 %a, i64 %b)
  call void @llvm.lifetime.end.p0(ptr %slot)
  ret i64 %m
}

; CHECK-LABEL: define i64 @not_leaf(
; CHECK-NOT: #
; CHECK-SAME: gc "cangjie"
define i64 @not_leaf(i64 %a, i64 %b) gc "cangjie" {
  %m = call i64 @llvm.umin.i64(i64 %a, i64 %b)
  call void @may_gc()
  ret i64 %m
}

; CHECK: attributes [[LEAF]] = {{{.*}}"cj_fast_call"{{.*}}"gc-leaf-function"
