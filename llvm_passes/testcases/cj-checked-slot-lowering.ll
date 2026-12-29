; RUN: opt -passes='cangjie-o0,cj-ir-verify<post-statepoint>,verify' -S %s | FileCheck %s

; The SDK backend independently infers heap membership from read results,
; even without !cj.heap.slot. Use the runtime domain check for these slots.
target triple = "x86_64-unknown-linux-gnu"
@root = external global ptr addrspace(1)
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1), ptr addrspace(1))
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @collect() gc "cangjie"

; CHECK-LABEL: @from_static(
; CHECK: call ptr addrspace(1) @llvm.cj.gcread.static.ref
; CHECK: call ptr addrspace(1) @CJ_MCC_ReadRefField(
define ptr addrspace(1) @from_static() gc "cangjie" {
  %obj = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  %slot = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @through_field(
; CHECK: @llvm.cj.gcread.ref(
; CHECK: @llvm.cj.gc.statepoint
; CHECK: @llvm.cj.gc.relocate
; CHECK: @CJ_MCC_ReadWeakRef(
; CHECK: @CJ_MCC_WriteRefField_Weak(
define ptr addrspace(1) @through_field(ptr addrspace(1) %base) gc "cangjie" {
  %obj = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %base, ptr addrspace(1) %base)
  call void @collect()
  %slot = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) null, ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 2)
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @native(
; CHECK: load ptr addrspace(1)
; CHECK: @CJ_MCC_ReadRefField(ptr addrspace(1) null,
; CHECK: @CJ_MCC_WriteRefField_Strong(
define ptr addrspace(1) @native(ptr addrspace(1) %base) gc "cangjie" {
  %obj = load ptr addrspace(1), ptr addrspace(1) %base
  %slot = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = load ptr addrspace(1), ptr addrspace(1) %slot
  store ptr addrspace(1) null, ptr addrspace(1) %slot
  ret ptr addrspace(1) %r
}
