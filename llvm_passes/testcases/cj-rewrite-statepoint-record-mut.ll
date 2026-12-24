; RUN: opt -passes=deadargelim,cj-rewrite-statepoint,cj-ir-verifier -S %s | FileCheck %s
; The base of a record_mut receiver has no uses before statepoints are
; rewritten. Dead argument elimination must keep it as long as the receiver is
; live, so that the receiver is relocated against its own base.
target triple = "x86_64-unknown-linux-gnu"
declare void @g(ptr) gc "cangjie"

define internal ptr addrspace(1) @native_after_base(ptr addrspace(1) %this, ptr addrspace(1) %base, ptr %buf) "record_mut" gc "cangjie" {
; CHECK-LABEL: @native_after_base(
; CHECK-SAME: ptr addrspace(1) %this, ptr addrspace(1) %base, ptr %buf)
; CHECK: "gc-live"(ptr addrspace(1) %this, ptr addrspace(1) %base)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
  call void @g(ptr %buf)
  ret ptr addrspace(1) %this
}

; A managed argument shifted into the base's slot would look like a valid base.
define internal ptr addrspace(1) @managed_after_base(ptr addrspace(1) %this, ptr addrspace(1) %base, ptr addrspace(1) %other) "record_mut" gc "cangjie" {
; CHECK-LABEL: @managed_after_base(
; CHECK-SAME: ptr addrspace(1) %this, ptr addrspace(1) %base, ptr addrspace(1) %other)
; CHECK: "gc-live"(ptr addrspace(1) %this, ptr addrspace(1) %base)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
  store i8 0, ptr addrspace(1) %other
  call void @g(ptr null)
  ret ptr addrspace(1) %this
}

define internal void @after_sret(ptr sret(i8) %out, ptr addrspace(1) %this, ptr addrspace(1) %base) "record_mut" gc "cangjie" {
; CHECK-LABEL: @after_sret(
; CHECK-SAME: ptr sret(i8) %out, ptr addrspace(1) %this, ptr addrspace(1) %base)
; CHECK: "gc-live"(ptr addrspace(1) %this, ptr addrspace(1) %base)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
  call void @g(ptr null)
  %v = load i8, ptr addrspace(1) %this
  store i8 %v, ptr %out
  ret void
}

define ptr addrspace(1) @caller(ptr addrspace(1) %p, ptr addrspace(1) %q, ptr %buf) gc "cangjie" {
  call void @after_sret(ptr sret(i8) %buf, ptr addrspace(1) %p, ptr addrspace(1) %p)
  %v = call ptr addrspace(1) @native_after_base(ptr addrspace(1) %p, ptr addrspace(1) %p, ptr %buf)
  %w = call ptr addrspace(1) @managed_after_base(ptr addrspace(1) %v, ptr addrspace(1) %v, ptr addrspace(1) %q)
  ret ptr addrspace(1) %w
}
