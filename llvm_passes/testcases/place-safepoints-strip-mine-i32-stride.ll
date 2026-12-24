; RUN: opt < %s -S -passes=cj-place-safepoints,verify | FileCheck %s

; A strided i32 loop whose limit may be poison masks the frozen distance down
; to a multiple of the stride. ~(stride - 1) has its upper 32 bits set, so the
; i32 constant must be built as a signed value.
; The limit is n | 3 so that SCEV cannot rule out overflow of the counter;
; otherwise the loop is treated as finite and gets no backedge poll.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

define i32 @strided_i32(ptr %a, i32 %n) gc "cangjie" {
; CHECK-LABEL: define i32 @strided_i32(
; CHECK:         %strip.limit = freeze i32 %limit
; CHECK:       strip.chunk:
; CHECK:         %strip.first = add i32 %strip.start, 4
; CHECK-NEXT:    %strip.dist = sub i32 %strip.limit, %strip.first
; CHECK-NEXT:    %strip.dist.aligned = and i32 %strip.dist, -4
; CHECK:       loop:
; CHECK-NOT:     CJ_MCC_HandleSafepoint
; CHECK:       strip.poll:
; CHECK:       strip.poll.backedge:
; CHECK:         CJ_MCC_HandleSafepoint
; CHECK:         br label %strip.chunk
entry:
  %limit = or i32 %n, 3
  br label %loop

loop:
  %iv = phi i32 [ 3, %entry ], [ %iv.next, %loop ]
  %sum = phi i32 [ 0, %entry ], [ %sum.next, %loop ]
  %gep = getelementptr inbounds i32, ptr %a, i32 %iv
  %val = load i32, ptr %gep, align 4
  %sum.next = add i32 %sum, %val
  %iv.next = add i32 %iv, 4
  %cmp = icmp slt i32 %iv.next, %limit
  br i1 %cmp, label %loop, label %exit

exit:
  ret i32 %sum.next
}
