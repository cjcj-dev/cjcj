; RUN: opt -cj-static-ref-cse=true -passes='verify,cj-barrier-opt,verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

@G = internal global ptr addrspace(1) null

declare void @llvm.cj.gcwrite.static.ref(ptr addrspace(1), ptr)
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare nonnull ptr addrspace(1) @make()

; Regression: pruning the dead %entry -> %join edge simplifies and deletes %p.
; Static-ref forwarding must track %p through RAUW/deletion via WeakTrackingVH
; rather than dereferencing a dangling Value* pointer.
; CHECK-LABEL: define ptr addrspace(1) @test_pruned_phi(
; CHECK-NOT: phi ptr addrspace(1)
; CHECK: call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %b, ptr @G)
; CHECK-NOT: @llvm.cj.gcread.static.ref
; CHECK: ret ptr addrspace(1) %b
define ptr addrspace(1) @test_pruned_phi(ptr addrspace(1) %a, ptr addrspace(1) %b) gc "cangjie" {
entry:
  %o = call ptr addrspace(1) @make()
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %o, ptr @G)
  %v = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @G)
  %c = icmp eq ptr addrspace(1) %v, null
  br i1 %c, label %join, label %live
live:
  br label %join
join:
  %p = phi ptr addrspace(1) [ %a, %entry ], [ %b, %live ]
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %p, ptr @G)
  %r = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @G)
  ret ptr addrspace(1) %r
}
