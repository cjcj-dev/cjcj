; RUN: opt -passes=cj-partial-escape-analysis -S %s | FileCheck %s
;
; Each iteration links its new node to the node of the previous iteration
; through the header PHI. Two nodes are live at once, so the allocation must
; stay a heap allocation inside the loop and must not become one entry alloca.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }

@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

; CHECK-LABEL: define i64 @chain(
; CHECK-NOT: alloca
; CHECK: loop:
; CHECK: call {{.*}}@CJ_MCC_NewObject(
define i64 @chain(i64 %n) gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
  %prev = phi ptr addrspace(1) [ null, %entry ], [ %node, %loop ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %val.addr = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %val.addr, align 8
  %next.addr = getelementptr i8, ptr addrspace(1) %node, i64 16
  store ptr addrspace(1) %prev, ptr addrspace(1) %next.addr, align 8
  %i.next = add i64 %i, 1
  %done = icmp sge i64 %i.next, %n
  br i1 %done, label %exit, label %loop

exit:
  %head.next.addr = getelementptr i8, ptr addrspace(1) %node, i64 16
  %second = load ptr addrspace(1), ptr addrspace(1) %head.next.addr, align 8
  %second.val.addr = getelementptr i8, ptr addrspace(1) %second, i64 8
  %v = load i64, ptr addrspace(1) %second.val.addr, align 8
  ret i64 %v
}

!0 = !{%ObjLayout.N undef}
