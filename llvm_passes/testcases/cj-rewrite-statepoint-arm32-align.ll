; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s

; The zeroing of a struct root uses the alignment of its slot. An ARM32 slot
; of references is only 4-byte aligned.

target datalayout = "e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64"
target triple = "armv7-unknown-linux-gnueabihf"

%String = type { ptr addrspace(1), i32, i32 }

declare void @may_gc() gc "cangjie"
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)

; CHECK-LABEL: @entry_slot(
; CHECK: call void @llvm.memset.p0.i64(ptr align 4 %a, i8 0, i64 12, i1 false)
; CHECK: call void @llvm.memset.p0.i64(ptr align 16 %b, i8 0, i64 12, i1 false)
define ptr addrspace(1) @entry_slot(i1 %c) gc "cangjie" {
entry:
  %a = alloca %String, align 4
  %b = alloca %String, align 16
  %p = select i1 %c, ptr %a, ptr %b
  call void @may_gc()
  %r = load ptr addrspace(1), ptr %p, align 4
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @lifetime_slot(
; CHECK: call void @llvm.lifetime.start.p0(ptr %a)
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 4 %a, i8 0, i64 12, i1 false)
; CHECK: call void @llvm.lifetime.start.p0(ptr %b)
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 8 %b, i8 0, i64 12, i1 false)
define ptr addrspace(1) @lifetime_slot(i1 %c) gc "cangjie" {
entry:
  %a = alloca %String, align 4
  %b = alloca %String, align 8
  br label %live
live:
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @llvm.lifetime.start.p0(ptr %b)
  %p = select i1 %c, ptr %a, ptr %b
  call void @may_gc()
  %r = load ptr addrspace(1), ptr %p, align 4
  call void @llvm.lifetime.end.p0(ptr %a)
  call void @llvm.lifetime.end.p0(ptr %b)
  ret ptr addrspace(1) %r
}
