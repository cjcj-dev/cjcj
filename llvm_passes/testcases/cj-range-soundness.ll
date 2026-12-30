; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

declare void @throw_oob() noreturn

; readonly constrains this access path. The writer may alias the bound.
define i64 @alias_bound(ptr readonly %len, ptr %writer, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @alias_bound(
; CHECK-NOT: bc.hoist
; CHECK-NOT: bc.fast
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit
body:
  %size = load i64, ptr %len
  %ok = icmp ult i64 %i, %size
  br i1 %ok, label %latch, label %oob
latch:
  store i64 0, ptr %writer
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret i64 %i
}

; A fault on the bound must occur after the independent observable store.
define i64 @store_before_bound(ptr %len, ptr noalias %flag, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @store_before_bound(
; CHECK-NOT: bc.hoist
; CHECK-NOT: bc.fast
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit
body:
  store volatile i64 1, ptr %flag
  %size = load i64, ptr %len
  %ok = icmp ult i64 %i, %size
  br i1 %ok, label %latch, label %oob
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret i64 %i
}

define i64 @divide_before_bound(ptr %len, i64 %divisor, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @divide_before_bound(
; CHECK-NOT: bc.hoist
; CHECK-NOT: bc.fast
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit
body:
  %quot = sdiv i64 %n, %divisor
  %size = load i64, ptr %len
  %ok = icmp ult i64 %i, %size
  br i1 %ok, label %latch, label %oob
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret i64 %i
}

; Degenerate conditional branch with identical targets (Succ0 == Succ1) proves
; nothing about the condition on entry to %merge; downstream CondBr must remain.
define i64 @degenerate_cond_br_no_fold(i64 %x) gc "cangjie" {
; CHECK-LABEL: define i64 @degenerate_cond_br_no_fold(
; CHECK:       %c2 = icmp slt i64 %x, 10
; CHECK:       br i1 %c2, label %t, label %f
entry:
  %c1 = icmp slt i64 %x, 10
  br i1 %c1, label %merge, label %merge

merge:
  %c2 = icmp slt i64 %x, 10
  br i1 %c2, label %t, label %f

t:
  ret i64 1

f:
  ret i64 2
}
