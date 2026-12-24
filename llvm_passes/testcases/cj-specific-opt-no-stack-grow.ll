; RUN: opt -passes='cj-specific-opt,cj-rewrite-statepoint,verify' -S %s | FileCheck %s
; cj-no-stack-grow suppresses only the function's own stack check. The body can
; still collect, so its callers and its own calls keep their statepoints.
target triple = "x86_64-unknown-linux-gnu"

declare void @may_gc() gc "cangjie"

; CHECK-LABEL: define void @no_grow(
; CHECK-NOT: CJ_MCC_StackCheck
; CHECK: @llvm.cj.gc.statepoint{{.*}}@may_gc
; CHECK: ret void
define void @no_grow() #0 gc "cangjie" {
  call void @may_gc()
  ret void
}

; CHECK-LABEL: define ptr addrspace(1) @caller(
; CHECK: @CJ_MCC_StackCheck
; CHECK: @llvm.cj.gc.statepoint{{.*}}@no_grow{{.*}}"gc-live"(ptr addrspace(1) %live)
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: ret ptr addrspace(1) [[R]]
define ptr addrspace(1) @caller(ptr addrspace(1) %live) gc "cangjie" {
  call void @no_grow()
  ret ptr addrspace(1) %live
}

; CHECK-LABEL: define void @grows(
; CHECK: @CJ_MCC_StackCheck
define void @grows() gc "cangjie" {
  call void @may_gc()
  ret void
}

; CHECK: attributes #{{[0-9]+}} = { "cj-no-stack-grow" }
attributes #0 = { "cj-no-stack-grow" }
