; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

declare void @throw_oob() noreturn

; Exercise multiple bounds checks across dominating and incomparable branches
; inside a versioned loop (verifying strict-weak-ordering DFS sort).
; CHECK-LABEL: define i64 @multi_branch_bc_sort(
; CHECK: bc.fast
define i64 @multi_branch_bc_sort(ptr noalias %a, ptr noalias %b, i64 %lenA, i64 %lenB, i64 %n, i1 %flag) gc "cangjie" {
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %acc = phi i64 [ 0, %entry ], [ %acc.next, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit
body:
  %okA = icmp ult i64 %i, %lenA
  br i1 %okA, label %branch, label %oob
branch:
  br i1 %flag, label %left, label %right
left:
  %okB1 = icmp ult i64 %i, %lenB
  br i1 %okB1, label %left.load, label %oob
left.load:
  %pa = getelementptr inbounds i64, ptr %a, i64 %i
  %va = load i64, ptr %pa
  br label %latch
right:
  %okB2 = icmp ult i64 %i, %lenB
  br i1 %okB2, label %right.load, label %oob
right.load:
  %pb = getelementptr inbounds i64, ptr %b, i64 %i
  %vb = load i64, ptr %pb
  br label %latch
latch:
  %v = phi i64 [ %va, %left.load ], [ %vb, %right.load ]
  %acc.next = add i64 %acc, %v
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret i64 %acc
}
