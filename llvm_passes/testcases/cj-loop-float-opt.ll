; RUN: opt -passes=cj-loop-float-opt -S %s | FileCheck %s
; A counted loop whose double induction is only converted with a saturating
; conversion is rewritten to i64. A raw fptosi may be poison, so it is left alone.

define i64 @saturating() {
; CHECK-LABEL: define i64 @saturating(
; CHECK: phi i64 [ 1, %entry ]
; CHECK-NOT: @llvm.fptosi.sat
; CHECK: add i64 %{{.*}}, 2
; CHECK: ret i64
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
  %sum = phi i64 [ 0, %entry ], [ %sum.next, %loop ]
  %x = phi double [ 1.000000e+00, %entry ], [ %x.next, %loop ]
  %v = call i64 @llvm.fptosi.sat.i64.f64(double %x)
  %sum.next = add i64 %sum, %v
  %x.next = fadd double %x, 2.000000e+00
  %i.next = add nuw nsw i64 %i, 1
  %done = icmp eq i64 %i.next, 100
  br i1 %done, label %exit, label %loop

exit:
  ret i64 %sum.next
}

define i64 @raw() {
; CHECK-LABEL: define i64 @raw(
; CHECK: phi double
; CHECK: fptosi double %x to i64
; CHECK: fadd double %x, 2.000000e+00
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
  %sum = phi i64 [ 0, %entry ], [ %sum.next, %loop ]
  %x = phi double [ 1.000000e+00, %entry ], [ %x.next, %loop ]
  %v = fptosi double %x to i64
  %sum.next = add i64 %sum, %v
  %x.next = fadd double %x, 2.000000e+00
  %i.next = add nuw nsw i64 %i, 1
  %done = icmp eq i64 %i.next, 100
  br i1 %done, label %exit, label %loop

exit:
  ret i64 %sum.next
}

declare i64 @llvm.fptosi.sat.i64.f64(double)
