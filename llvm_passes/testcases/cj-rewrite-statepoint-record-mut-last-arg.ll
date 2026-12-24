; RUN: opt -passes=cj-rewrite-statepoint -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"
declare void @g(ptr) gc "cangjie"

; Without a companion the receiver is its own base.
define ptr addrspace(1) @last_arg(ptr addrspace(1) %this) "record_mut" gc "cangjie" {
; CHECK-LABEL: @last_arg(
; CHECK: "gc-live"(ptr addrspace(1) %this)
; CHECK: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 0, i32 0)
  call void @g(ptr null)
  ret ptr addrspace(1) %this
}
