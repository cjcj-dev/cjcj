; RUN: opt -cj-agg-safepoint -passes=cj-place-safepoints,verify -S %s | FileCheck %s

; Zero exit weights in either direction must not cause division by zero.
define void @true_latch(ptr %p) gc "statepoint-example" {
; CHECK-LABEL: @true_latch(
; CHECK: loop:
; CHECK: call void @do_safepoint()
; CHECK: br i1
entry:
  br label %loop
loop:
  %again = load volatile i1, ptr %p
  br i1 %again, label %loop, label %exit, !prof !0
exit:
  ret void
}

define void @false_latch(ptr %p) gc "statepoint-example" {
; CHECK-LABEL: @false_latch(
; CHECK: loop:
; CHECK: call void @do_safepoint()
; CHECK: br i1
entry:
  br label %loop
loop:
  %done = load volatile i1, ptr %p
  br i1 %done, label %exit, label %loop, !prof !1
exit:
  ret void
}

; A likely exit does not give an upper bound on the trip count.
define void @cold_backedge(ptr %p) gc "statepoint-example" {
; CHECK-LABEL: @cold_backedge(
; CHECK: loop:
; CHECK: call void @do_safepoint()
; CHECK: br i1
entry:
  br label %loop
loop:
  %again = load volatile i1, ptr %p
  br i1 %again, label %loop, label %exit, !prof !2
exit:
  ret void
}

declare void @do_safepoint()
define void @gc.safepoint_poll() {
  call void @do_safepoint()
  ret void
}

!0 = !{!"branch_weights", i32 1000, i32 0}
!1 = !{!"branch_weights", i32 0, i32 1000}
!2 = !{!"branch_weights", i32 1, i32 1000}
