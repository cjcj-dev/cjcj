; RUN: opt -passes='cj-partial-escape-analysis,verify' -S %s | FileCheck %s
; RUN: opt -cj-max-stack-obj=32 -passes='cj-partial-escape-analysis,verify' -S %s | FileCheck %s --check-prefix=SMALL
; RUN: opt -passes='cj-runtime-lowering,function(instcombine,simplifycfg),cj-partial-escape-analysis,verify' -S %s | FileCheck %s --check-prefix=LOWER

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ArrayBase = type { i64 }
%Bytes = type { %ArrayBase, [0 x i8] }
@bytes = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 1, ptr null, i32 0, i8 1, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
@final = global %TypeInfo { ptr null, i8 -126, i8 2, i16 0, i32 1, ptr null, i32 0, i8 1, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
declare noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr, i64)
declare noalias ptr addrspace(1) @CJ_MCC_NewLocalArray8(ptr, i64)

; The alloca reserves 31 bytes, but the visible length changes each iteration.
; Even the length computation depends on the loop IV.
define i8 @scratch(i64 %count) gc "cangjie" {
; CHECK-LABEL: @scratch(
; CHECK: alloca { ptr, { %ArrayBase, [31 x i8] } }
; CHECK: loop:
; CHECK: %length = or
; CHECK-NOT: @CJ_MCC_NewArray8
; CHECK: store i64 %length,
; CHECK: @llvm.memset.p0.i64({{.*}}i8 0, i64 31, i1 false)
; CHECK: ret i8
; SMALL-LABEL: @scratch(
; SMALL: call noalias ptr addrspace(1) @CJ_MCC_NewArray8
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %last = and i64 %i, 31
  %length = or i64 %last, 1
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @bytes, i64 %length)
  %p = getelementptr inbounds i8, ptr addrspace(1) %a, i64 16
  %v = load i8, ptr addrspace(1) %p
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, %count
  br i1 %more, label %loop, label %exit
exit:
  ret i8 %v
}

define ptr addrspace(1) @escape(i64 %n) gc "cangjie" {
; CHECK-LABEL: @escape(
; CHECK: %a = call noalias ptr addrspace(1) @CJ_MCC_NewArray8
; CHECK: ret ptr addrspace(1) %a
  %length = and i64 %n, 31
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @bytes, i64 %length)
  ret ptr addrspace(1) %a
}

define void @keep_allocators(i64 %n, i1 %cond) gc "cangjie" {
; CHECK-LABEL: @keep_allocators(
; CHECK-NOT: alloca
; CHECK: @CJ_MCC_NewLocalArray8(ptr @bytes, i64 %length)
; CHECK: @CJ_MCC_NewArray8(ptr @final, i64 %length)
; CHECK: @CJ_MCC_NewArray8(ptr @bytes, i64 %negative)
; CHECK: @CJ_MCC_NewArray8(ptr @bytes, i64 %large)
  %length = and i64 %n, 31
  %negative = select i1 %cond, i64 -1, i64 32
  %large = and i64 %n, 4095
  %local = call noalias ptr addrspace(1) @CJ_MCC_NewLocalArray8(ptr @bytes, i64 %length)
  %fin = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @final, i64 %length)
  %bad = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @bytes, i64 %negative)
  %big = call noalias ptr addrspace(1) @CJ_MCC_NewArray8(ptr @bytes, i64 %large)
  ret void
}

declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)
; LOWER-LABEL: @pipeline(
; LOWER: alloca { ptr, { %ArrayBase, [31 x i8] } }
; LOWER-NOT: @CJ_MCC_NewArray8
; LOWER: store i64 %length,
; LOWER: ret i8
define i8 @pipeline(i64 %n) gc "cangjie" {
  %last = and i64 %n, 31
  %length = or i64 %last, 1
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @bytes, i64 %length, i64 1)
  %p = getelementptr inbounds i8, ptr addrspace(1) %a, i64 16
  %v = load i8, ptr addrspace(1) %p
  ret i8 %v
}
!0 = !{%Bytes undef}
