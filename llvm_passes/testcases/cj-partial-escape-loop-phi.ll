; RUN: opt -passes=cj-partial-escape-analysis -S %s | FileCheck %s --check-prefixes=CHECK,PEA
; RUN: opt -cj-disable-partial-ea -passes=cj-partial-escape-analysis -S %s | FileCheck %s
;
; Each iteration links its new node to the node of the previous iteration
; through the header PHI. Two nodes are live at once, so the allocation must
; stay a heap allocation inside the loop and must not become one entry alloca.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }
%ObjLayout.Box = type { ptr addrspace(1), ptr addrspace(1) }

@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
@Box.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775805 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !1

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @publish(ptr addrspace(1))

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

; The header PHI has just one neighbor and is removed before the merge.
; At exit %prev must still refer to the node from the first iteration.
; CHECK-LABEL: define i64 @if_else_chain(
; CHECK-NOT: alloca
; CHECK: loop:
; CHECK: %node = call {{.*}}@CJ_MCC_NewObject(
define i64 @if_else_chain() gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %merge ]
  %prev = phi ptr addrspace(1) [ null, %entry ], [ %chosen, %merge ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %addr = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %addr, align 8
  %flag = icmp eq i64 %i, 0
  br i1 %flag, label %then, label %else

then:
  br label %merge

else:
  br label %merge

merge:
  %chosen = phi ptr addrspace(1) [ %node, %then ], [ %prev, %else ]
  %next = add i64 %i, 1
  %done = icmp eq i64 %next, 3
  br i1 %done, label %exit, label %loop

exit:
  %old = getelementptr i8, ptr addrspace(1) %prev, i64 8
  %v = load i64, ptr addrspace(1) %old, align 8
  ret i64 %v
}

; The same cycle through a select must also keep distinct allocations.
; CHECK-LABEL: define i64 @select_sliding_window(
; CHECK-NOT: alloca
; CHECK: loop:
; CHECK: %node = call {{.*}}@CJ_MCC_NewObject(
define i64 @select_sliding_window() gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %prev = phi ptr addrspace(1) [ null, %entry ], [ %chosen, %loop ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %addr = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %addr, align 8
  %flag = icmp eq i64 %i, 0
  %chosen = select i1 %flag, ptr addrspace(1) %node, ptr addrspace(1) %prev
  %next = add i64 %i, 1
  %done = icmp eq i64 %next, 3
  br i1 %done, label %exit, label %loop

exit:
  %old = getelementptr i8, ptr addrspace(1) %prev, i64 8
  %v = load i64, ptr addrspace(1) %old, align 8
  ret i64 %v
}

; Only the second field of %box is published. Depth analysis treats both
; fields as escaping, but field-sensitive PEA must also follow the backedge
; through %chosen and visit %node even when it sees null first.
; CHECK-LABEL: define i64 @pea_break_early_proven(
; PEA: alloca { ptr, %ObjLayout.Box }
; CHECK: loop:
; CHECK: %node = call {{.*}}@CJ_MCC_NewObject(
; CHECK: %other = call {{.*}}@CJ_MCC_NewObject(
define i64 @pea_break_early_proven() gc "cangjie" {
entry:
  %seed = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %prev = phi ptr addrspace(1) [ %seed, %entry ], [ %chosen, %loop ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %addr = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %addr, align 8
  %box = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 24)
  %first = getelementptr i8, ptr addrspace(1) %box, i64 8
  store ptr addrspace(1) %node, ptr addrspace(1) %first, align 8
  %second = getelementptr i8, ptr addrspace(1) %box, i64 16
  %other = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  store ptr addrspace(1) %other, ptr addrspace(1) %second, align 8
  %out = load ptr addrspace(1), ptr addrspace(1) %second, align 8
  call void @publish(ptr addrspace(1) %out)
  %flag = icmp eq i64 %i, 0
  %chosen = select i1 %flag, ptr addrspace(1) %node, ptr addrspace(1) null
  %next = add i64 %i, 1
  %done = icmp eq i64 %next, 2
  br i1 %done, label %exit, label %loop

exit:
  %old = getelementptr i8, ptr addrspace(1) %prev, i64 8
  %v = load i64, ptr addrspace(1) %old, align 8
  ret i64 %v
}

; Only integers cross the backedge, so one stack slot suffices.
; CHECK-LABEL: define i64 @iteration_local(
; CHECK: entry:
; CHECK: alloca
; CHECK: loop:
; CHECK-NOT: @CJ_MCC_NewObject(
; CHECK: ret i64
define i64 @iteration_local(i64 %n) gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %sum = phi i64 [ 0, %entry ], [ %total, %loop ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %addr = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %addr, align 8
  %v = load i64, ptr addrspace(1) %addr, align 8
  %total = add i64 %sum, %v
  %next = add i64 %i, 1
  %done = icmp sge i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret i64 %total
}

; The header PHI can also start with an object allocated once outside the
; loop. Its lifetime already spans every iteration.
; CHECK-LABEL: define i1 @preheader_local(
; CHECK: entry:
; CHECK: alloca
; CHECK-NOT: @CJ_MCC_NewObject(
; CHECK: ret i1
define i1 @preheader_local(i64 %n) gc "cangjie" {
entry:
  %seed = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %prev = phi ptr addrspace(1) [ %seed, %entry ], [ null, %loop ]
  %next = add i64 %i, 1
  %done = icmp sge i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  %present = icmp ne ptr addrspace(1) %prev, null
  ret i1 %present
}

; The initial value is stack memory. A derived pointer from the next
; allocation stays live until after the next iteration writes its payload.
; CHECK-LABEL: define i64 @carried_field(
; CHECK: %node = call {{.*}}@CJ_MCC_NewObject(
; CHECK: ret i64
define i64 @carried_field(i64 %n) gc "cangjie" {
entry:
  %seed = alloca i64
  store i64 -1, ptr %seed
  %first = addrspacecast ptr %seed to ptr addrspace(1)
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %prev = phi ptr addrspace(1) [ %first, %entry ], [ %field, %loop ]
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %node, i64 8
  store i64 %i, ptr addrspace(1) %field
  %value = load i64, ptr addrspace(1) %prev
  %next = add i64 %i, 1
  %done = icmp uge i64 %next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret i64 %value
}

!0 = !{%ObjLayout.N undef}
!1 = !{%ObjLayout.Box undef}
