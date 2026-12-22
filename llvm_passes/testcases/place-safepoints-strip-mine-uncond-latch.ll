; RUN: opt < %s -S -passes=cangjie-o0,verify | FileCheck %s
; RUN: opt < %s -S -passes=cj-place-safepoints,verify | FileCheck %s

; A header-counted loop whose latch branches back unconditionally must be
; strip-mined: the inner chunk stays poll-free and the only backedge poll sits
; on strip.poll.backedge.
; "place-safepoints" would select LLVM's built-in function pass instead.

define i64 @header_counted_uncond_latch(ptr %a, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @header_counted_uncond_latch(
; CHECK:       entry:
; CHECK:         %strip.limit = freeze i64 %n
; CHECK:         br label %strip.chunk
; CHECK:       strip.chunk:
; CHECK:         %strip.start = phi i64 [ 0, %entry ], [ %iv, %strip.poll.backedge ]
; CHECK:         %strip.stop = add i64 %strip.start, %strip.step
; CHECK-NEXT:    br label %header
; CHECK:       header:
; CHECK:         %strip.done = icmp eq i64 %iv, %strip.stop
; CHECK-NEXT:    br i1 %strip.done, label %strip.poll, label %latch
; CHECK:       latch:
; CHECK-NOT:     CJ_MCC_HandleSafepoint
; CHECK:         br label %header
; CHECK:       strip.poll:
; CHECK-NEXT:    %cmp = icmp slt i64 %iv, %strip.limit
; CHECK-NEXT:    br i1 %cmp, label %strip.poll.backedge, label %exit
; CHECK:       strip.poll.backedge:
; CHECK:         CJ_MCC_HandleSafepoint
; CHECK:         br label %strip.chunk
; CHECK:       exit:
entry:
  br label %header

header:
  %iv = phi i64 [ 0, %entry ], [ %iv.next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum.next, %latch ]
  %cmp = icmp slt i64 %iv, %n
  br i1 %cmp, label %latch, label %exit

latch:
  %gep = getelementptr inbounds i64, ptr %a, i64 %iv
  %val = load i64, ptr %gep, align 8
  %sum.next = add i64 %sum, %val
  %iv.next = add nsw i64 %iv, 1
  br label %header

exit:
  ret i64 %sum
}
