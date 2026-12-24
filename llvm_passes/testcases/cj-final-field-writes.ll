; RUN: opt %s -aa-pipeline=basic-aa,cj-alias-analysis -passes=cj-final-field-cse -S | FileCheck %s
; RUN: opt %s -aa-pipeline=basic-aa,cj-alias-analysis -passes='cj-runtime-lowering,function(cj-final-field-cse)' -S | FileCheck %s --check-prefix=LOWERED

target triple = "x86_64-unknown-linux-gnu"

declare void @llvm.cj.maybe.local.write.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @CJ_MCC_MaybeLocalWriteGeneric(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.masked.store.v2i64.p1(<2 x i64>, ptr addrspace(1), <2 x i1>)
declare void @llvm.memset.element.unordered.atomic.p1.i64(ptr addrspace(1), i8, i64, i32 immarg)
declare void @"_CN4test3Box6<init>Hv"(ptr addrspace(1))

; The same write must block reuse both before and after runtime lowering.
; CHECK-LABEL: @local_write(
; CHECK: %a = load i64
; CHECK: call void @llvm.cj.maybe.local.write.generic(
; CHECK: %b = load i64
; CHECK: add i64 %a, %b
; LOWERED-LABEL: @local_write(
; LOWERED: %a = load i64
; LOWERED: call void @CJ_MCC_MaybeLocalWriteGeneric(
; LOWERED: %b = load i64
; LOWERED: add i64 %a, %b
define i64 @local_write(ptr addrspace(1) %obj, ptr addrspace(1) %v) gc "cangjie" {
  %p = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @llvm.cj.maybe.local.write.generic(ptr addrspace(1) %obj, ptr addrspace(1) %p, ptr addrspace(1) %v, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; CHECK-LABEL: @runtime_write(
; CHECK: %a = load i64
; CHECK: call void @CJ_MCC_MaybeLocalWriteGeneric(
; CHECK: %b = load i64
; CHECK: add i64 %a, %b
define i64 @runtime_write(ptr addrspace(1) %p, ptr addrspace(1) %other, ptr addrspace(1) %v) {
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @CJ_MCC_MaybeLocalWriteGeneric(ptr addrspace(1) %other, ptr addrspace(1) %p, ptr addrspace(1) %v, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; CHECK-LABEL: @masked_write(
; CHECK: %a = load i64
; CHECK: call void @llvm.masked.store
; CHECK: %b = load i64
; CHECK: add i64 %a, %b
define i64 @masked_write(ptr addrspace(1) %p, <2 x i64> %v, <2 x i1> %mask) {
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @llvm.masked.store.v2i64.p1(<2 x i64> %v, ptr addrspace(1) align 8 %p, <2 x i1> %mask)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; CHECK-LABEL: @atomic_write(
; CHECK: %a = load i64
; CHECK: call void @llvm.memset.element.unordered.atomic
; CHECK: %b = load i64
; CHECK: add i64 %a, %b
define i64 @atomic_write(ptr addrspace(1) %p) {
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @llvm.memset.element.unordered.atomic.p1.i64(ptr addrspace(1) align 8 %p, i8 0, i64 8, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; CHECK-LABEL: @constructor(
; CHECK: %a = load i64
; CHECK: call void @"_CN4test3Box6<init>Hv"
; CHECK: %b = load i64
; CHECK: add i64 %a, %b
define i64 @constructor(ptr addrspace(1) %obj) {
  %p = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @"_CN4test3Box6<init>Hv"(ptr addrspace(1) %obj)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

; CHECK-LABEL: @disjoint_write(
; CHECK: %a = load i64
; CHECK: call void @CJ_MCC_MaybeLocalWriteGeneric(
; CHECK-NOT: load i64
; CHECK: add i64 %a, %a
define i64 @disjoint_write(ptr addrspace(1) noalias %p, ptr addrspace(1) %other, ptr addrspace(1) %v) {
  %a = load i64, ptr addrspace(1) %p, !cj.final !0
  call void @CJ_MCC_MaybeLocalWriteGeneric(ptr addrspace(1) %other, ptr addrspace(1) %other, ptr addrspace(1) %v, i32 8)
  %b = load i64, ptr addrspace(1) %p, !cj.final !0
  %sum = add i64 %a, %b
  ret i64 %sum
}

!0 = !{}
