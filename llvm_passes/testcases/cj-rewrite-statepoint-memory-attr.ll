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

; CHECK-NOT: attributes [[ATTR]] = {{.*}}{{memory\(|nosync|nofree}}
; CHECK: attributes [[ATTR]] = { {{.*}}"kept"
attributes #0 = { memory(argmem: read) nosync nofree "kept" }
attributes #1 = { memory(none) nosync nofree "kept" }
