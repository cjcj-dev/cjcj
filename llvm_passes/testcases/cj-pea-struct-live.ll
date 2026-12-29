; RUN: opt -passes='cj-partial-escape-analysis,cj-rewrite-statepoint,verify' -S %s | FileCheck %s
; RUN: opt -cj-disable-partial-ea -passes='cj-partial-escape-analysis,cj-rewrite-statepoint,verify' -S %s | FileCheck %s
;
; A reload of the iterator field can be hoisted above a safepoint. Its
; result looks like a heap root even if the field held a stack address.
; Keep the array on the heap whenever its address is stored. An already
; scalarized iterator uses the array directly and needs only a struct root.

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ArrayBase = type { i64 }
%ArrayLayout.Ref = type { %ArrayBase, [0 x ptr addrspace(1)] }
%ObjLayout.Iterator = type { ptr addrspace(1), i64 }

@Array.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
@Iterator.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775807 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !1

declare noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr, i64)
declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @future_get() gc "cangjie"

; CHECK-LABEL: @iterator(
; CHECK: alloca { ptr, %ObjLayout.Iterator }
; CHECK-NOT: alloca {{.*}}%ArrayBase
; CHECK: @llvm.cj.gc.statepoint({{.*}}@CJ_MCC_NewObjArray,
; CHECK: [[HEAP:%.*]] = call ptr addrspace(1) @llvm.cj.gc.result.p1(
; CHECK: store ptr addrspace(1) [[HEAP]], ptr addrspace(1) %field
; CHECK: [[RELOAD:%.*]] = load ptr addrspace(1), ptr %
; CHECK: @future_get, {{.*}} [ "gc-live"(ptr addrspace(1) [[RELOAD]]) ]
define ptr addrspace(1) @iterator(ptr addrspace(1) %worker) gc "cangjie" {
entry:
  %array = call noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr @Array.ti, i64 8)
  %slot = getelementptr inbounds i8, ptr addrspace(1) %array, i64 16
  store ptr addrspace(1) %worker, ptr addrspace(1) %slot, align 8
  %iter = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Iterator.ti, i32 24)
  %field = getelementptr inbounds i8, ptr addrspace(1) %iter, i64 8
  store ptr addrspace(1) %array, ptr addrspace(1) %field, align 8
  %loaded = load ptr addrspace(1), ptr addrspace(1) %field, align 8
  call void @future_get()
  %next = getelementptr inbounds i8, ptr addrspace(1) %loaded, i64 16
  %result = load ptr addrspace(1), ptr addrspace(1) %next, align 8
  ret ptr addrspace(1) %result
}

; CHECK-LABEL: @barrier(
; CHECK: alloca { ptr, %ObjLayout.Iterator }
; CHECK-NOT: alloca {{.*}}%ArrayBase
; CHECK: @llvm.cj.gc.statepoint({{.*}}@CJ_MCC_NewObjArray,
; CHECK: [[HEAP:%.*]] = call ptr addrspace(1) @llvm.cj.gc.result.p1(
; CHECK: %chosen = select i1 %cond, ptr addrspace(1) [[HEAP]], ptr addrspace(1) null
; CHECK: store ptr addrspace(1) %chosen, ptr %
define void @barrier(i1 %cond) gc "cangjie" {
entry:
  %array = call noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr @Array.ti, i64 8)
  %iter = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Iterator.ti, i32 24)
  %field = getelementptr inbounds i8, ptr addrspace(1) %iter, i64 8
  %chosen = select i1 %cond, ptr addrspace(1) %array, ptr addrspace(1) null
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %chosen, ptr addrspace(1) %iter, ptr addrspace(1) %field, i32 1)
  ret void
}

; CHECK-LABEL: @scalarized(
; CHECK: [[ARRAY:%.*]] = alloca { ptr, { %ArrayBase, [8 x ptr addrspace(1)] } }
; CHECK-NOT: "gc-live"
; CHECK: @future_get, {{.*}} [ "struct-live"(ptr [[ARRAY]]) ]
; CHECK-NOT: "gc-live"
; CHECK: ret ptr addrspace(1)
define ptr addrspace(1) @scalarized(ptr addrspace(1) %worker, i64 %index) gc "cangjie" {
entry:
  %array = call noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr @Array.ti, i64 8)
  %slot = getelementptr inbounds i8, ptr addrspace(1) %array, i64 16
  store ptr addrspace(1) %worker, ptr addrspace(1) %slot, align 8
  call void @future_get()
  %pos = getelementptr inbounds ptr addrspace(1), ptr addrspace(1) %slot, i64 %index
  %result = load ptr addrspace(1), ptr addrspace(1) %pos, align 8
  ret ptr addrspace(1) %result
}

!0 = !{%ArrayLayout.Ref undef}
!1 = !{%ObjLayout.Iterator undef}
