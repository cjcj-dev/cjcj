; RUN: opt -passes=cj-specific-opt -S %s | FileCheck %s
; LLVM 23 spells readnone and readonly functions as memory(...). Lookups that
; only read must still fuse; one that may write must not.
target triple = "x86_64-unknown-linux-gnu"

declare ptr @CJ_MCC_GetMTable(ptr, ptr) #0
declare ptr @CJ_MCC_GetMethodOuterTI(ptr, ptr, i64) #0
declare void @use(ptr, ptr)

define void @fuse(ptr noundef %ti, ptr noundef %itf) gc "cangjie" {
; CHECK-LABEL: define void @fuse(
; CHECK-NOT: @CJ_MCC_GetMTable(
; CHECK: call ptr @CJ_MCC_GetMTableAndOuterTI(
; CHECK-NOT: @CJ_MCC_GetMethodOuterTI(
; CHECK: ret void
  %table = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
  %method = load ptr, ptr %table, align 8
  %outer = call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %itf, i64 0)
  call void @use(ptr %method, ptr %outer)
  ret void
}

define void @writes(ptr noundef %ti, ptr noundef %itf) gc "cangjie" {
; CHECK-LABEL: define void @writes(
; CHECK: call ptr @CJ_MCC_GetMTable(
; CHECK: call ptr @CJ_MCC_GetMethodOuterTI(
; CHECK: ret void
  %table = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf) #1
  %method = load ptr, ptr %table, align 8
  %outer = call ptr @CJ_MCC_GetMethodOuterTI(ptr %ti, ptr %itf, i64 0)
  call void @use(ptr %method, ptr %outer)
  ret void
}

attributes #0 = { mustprogress nounwind speculatable willreturn memory(none) "cj-runtime" "gc-leaf-function" }
attributes #1 = { memory(argmem: write) }
