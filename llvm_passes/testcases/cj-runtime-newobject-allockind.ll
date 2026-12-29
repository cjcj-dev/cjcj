; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck --check-prefix=ATTR %s
; RUN: opt -passes='cj-runtime-lowering,default<O2>' -S < %s | FileCheck %s

; Unused heap allocations can still throw OutOfMemoryError, so runtime
; lowering must not attach allockind("alloc") or nounwind, and O2 must retain
; unused @CJ_MCC_NewObject calls as well as header loads, unwinds, and
; finalizer registrations.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@A.ti = external global i8

declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare ptr addrspace(1) @CJ_MCC_OnFinalizerCreated(ptr addrspace(1))
declare void @use(ptr addrspace(1))
declare i32 @pers(...)

; ATTR-NOT: allockind
; ATTR-NOT: alloc-family
; ATTR-DAG: declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32) #[[NEW:[0-9]+]]
; ATTR-DAG: attributes #[[NEW]] = { {{("[a-z-]+" ?)+}} }

; CHECK-LABEL: @dead(
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewObject(
; CHECK: ret void
define void @dead() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @A.ti, i32 8)
  ret void
}

; CHECK-LABEL: @header(
; CHECK: [[O:%[a-z0-9.]+]] = {{.*}}call {{.*}}ptr addrspace(1) @CJ_MCC_NewObject(
; CHECK: [[TI:%[a-z0-9.]+]] = load ptr, ptr addrspace(1) [[O]]
; CHECK: ret ptr [[TI]]
define ptr @header() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @A.ti, i32 8)
  %ti = load ptr, ptr addrspace(1) %o, align 8
  ret ptr %ti
}

; CHECK-LABEL: @unwind(
; CHECK: [[O:%[a-z0-9.]+]] = invoke {{.*}}ptr addrspace(1) @CJ_MCC_NewObject(
; CHECK-NEXT: to label %{{.*}} unwind label %[[LP:.*]]
; CHECK: call void @use(ptr addrspace(1) {{.*}}[[O]])
; CHECK: [[LP]]:
; CHECK-NEXT: landingpad
; CHECK-NEXT: catch ptr null
define i32 @unwind() gc "cangjie" personality ptr @pers {
  %o = invoke ptr addrspace(1) @llvm.cj.malloc.object(ptr @A.ti, i32 8)
          to label %ok unwind label %lp
ok:
  call void @use(ptr addrspace(1) %o)
  ret i32 0
lp:
  %l = landingpad { ptr, i32 }
          catch ptr null
  ret i32 1
}

; CHECK-LABEL: @finalizer(
; CHECK: [[O:%[a-z0-9.]+]] = {{.*}}call {{.*}}ptr addrspace(1) @CJ_MCC_NewObject(
; CHECK: call ptr addrspace(1) @CJ_MCC_OnFinalizerCreated(ptr addrspace(1) {{.*}}[[O]])
; CHECK: ret void
define void @finalizer() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @A.ti, i32 8)
  %f = call ptr addrspace(1) @CJ_MCC_OnFinalizerCreated(ptr addrspace(1) %o)
  ret void
}
