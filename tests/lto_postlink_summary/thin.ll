; The only implementation of "shape" is in lib.ll. This module can call it
; directly only if the pipeline imports the resolution from the summary index.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@vtable = external constant [1 x ptr]

; CHECK-LABEL: define {{.*}}@dispatch(
; CHECK-NOT: call i32 %
; CHECK: call i32 @impl(
; CHECK-NOT: call i32 %
; CHECK: ret i32
define i32 @dispatch(ptr %obj, i32 %x) noinline {
  %vt = load ptr, ptr %obj
  %ok = call i1 @llvm.type.test(ptr %vt, metadata !"shape")
  call void @llvm.assume(i1 %ok)
  %fn = load ptr, ptr %vt
  %r = call i32 %fn(ptr %obj, i32 %x)
  ret i32 %r
}

define void @_start(i32 %x) {
  %obj = alloca ptr
  store ptr @vtable, ptr %obj
  %r = call i32 @dispatch(ptr %obj, i32 %x)
  store volatile i32 %r, ptr %obj
  ret void
}

declare i1 @llvm.type.test(ptr, metadata)
declare void @llvm.assume(i1)
