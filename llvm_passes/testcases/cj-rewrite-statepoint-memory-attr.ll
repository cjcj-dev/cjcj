; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s
; A statepoint may run the collector, so it must not keep the memory effects of
; the call it replaces. The verifier rejects one that does.
target triple = "x86_64-unknown-linux-gnu"
declare void @may_gc(ptr addrspace(1)) gc "cangjie"

define ptr addrspace(1) @argmem_read(ptr addrspace(1) %o) gc "cangjie" {
; CHECK-LABEL: @argmem_read(
; CHECK: @llvm.cj.gc.statepoint{{.*}} [[ATTR:#[0-9]+]] [ {{.*}}"gc-live"(ptr addrspace(1) %o
; CHECK: @llvm.cj.gc.relocate.p1(
  call void @may_gc(ptr addrspace(1) %o) #0
  ret ptr addrspace(1) %o
}

define ptr addrspace(1) @memory_none(ptr addrspace(1) %o) gc "cangjie" {
; CHECK-LABEL: @memory_none(
; CHECK: @llvm.cj.gc.statepoint{{.*}} [[ATTR]] [ {{.*}}"gc-live"(ptr addrspace(1) %o
; CHECK: @llvm.cj.gc.relocate.p1(
  call void @may_gc(ptr addrspace(1) %o) #1
  ret ptr addrspace(1) %o
}

attributes #0 = { memory(argmem: read) nosync nofree "kept" }
attributes #1 = { memory(none) nosync nofree "kept" }

; The original callee may use `returned`, but that attribute must not survive
; on the token-returning statepoint intrinsic.
declare ptr addrspace(1) @returns_arg(ptr addrspace(1) returned nonnull align 8 captures(ret: address, provenance)) gc "cangjie"

define ptr addrspace(1) @returned_arg(ptr addrspace(1) %p) gc "cangjie" {
; CHECK-LABEL: @returned_arg(
; CHECK: %token = call token {{.*}} @llvm.cj.gc.statepoint
; CHECK-NOT: returned
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gc.result.p1
; CHECK-NOT: attributes #1 = {{.*}}{{memory\(|nosync|nofree}}
; CHECK: attributes #1 = { "kept" }
  %r = call ptr addrspace(1) @returns_arg(ptr addrspace(1) returned nonnull align 8 captures(ret: address, provenance) %p)
  ret ptr addrspace(1) %r
}
