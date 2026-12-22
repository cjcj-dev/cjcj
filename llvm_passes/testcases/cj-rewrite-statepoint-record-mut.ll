; RUN: opt -passes=deadargelim,cj-rewrite-statepoint -S %s | FileCheck %s
; Dead argument elimination can remove the unused base of a record_mut
; receiver. A plain pointer shifted into its slot cannot be a GC base.
target triple = "x86_64-unknown-linux-gnu"
declare void @g(ptr) gc "cangjie"

define internal ptr addrspace(1) @removed_base(ptr addrspace(1) %this, ptr addrspace(1) %base, ptr %buf) "record_mut" gc "cangjie" {
; CHECK-LABEL: @removed_base(
; CHECK: "gc-live"(ptr addrspace(1) %this)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 0, i32 0)
  call void @g(ptr %buf)
  ret ptr addrspace(1) %this
}

define ptr addrspace(1) @caller(ptr addrspace(1) %p, ptr %buf) gc "cangjie" {
  %v = call ptr addrspace(1) @removed_base(ptr addrspace(1) %p, ptr addrspace(1) null, ptr %buf)
  ret ptr addrspace(1) %v
}

define ptr addrspace(1) @last_arg(ptr addrspace(1) %this) "record_mut" gc "cangjie" {
; CHECK-LABEL: @last_arg(
; CHECK: "gc-live"(ptr addrspace(1) %this)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 0, i32 0)
  call void @g(ptr null)
  ret ptr addrspace(1) %this
}

; With a surviving companion, keep the distinct base live even after sret.
define void @paired(ptr sret(i8) %out, ptr addrspace(1) %this, ptr addrspace(1) %base) "record_mut" gc "cangjie" {
; CHECK-LABEL: @paired(
; CHECK: "gc-live"(ptr addrspace(1) %this, ptr addrspace(1) %base)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
  call void @g(ptr null)
  %v = load i8, ptr addrspace(1) %this
  store i8 %v, ptr %out
  ret void
}
