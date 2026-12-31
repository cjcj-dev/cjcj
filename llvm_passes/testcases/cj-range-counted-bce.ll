; RUN: opt -enable-cj-loop-bc-version=false -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s --check-prefix=DEFAULT
; Direct proofs should work without versioning. Unproven checks may still be
; versioned under a runtime guard but must survive on the original path.

declare void @throw_oob() noreturn

define void @direct_length(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @direct_length(
; DEFAULT-LABEL: @direct_length(
; CHECK-NOT: @throw_oob
; CHECK: ret void
; DEFAULT-NOT: bc.fast
; DEFAULT-NOT: @throw_oob
; DEFAULT: ret void
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %body, label %exit
body:
  %bad = icmp uge i64 %i, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @guarded_limit(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @guarded_limit(
; DEFAULT-LABEL: @guarded_limit(
; CHECK-NOT: @throw_oob
; CHECK: ret void
; DEFAULT-NOT: bc.fast
; DEFAULT-NOT: @throw_oob
; DEFAULT: ret void
entry:
  %fits = icmp sle i64 %n, %len
  br i1 %fits, label %pre, label %exit
pre:
  br label %header
header:
  %i = phi i64 [ 0, %pre ], [ %next, %latch ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %exit
body:
  %bad = icmp uge i64 %i, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @slice(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @slice(
; DEFAULT-LABEL: @slice(
; CHECK-NOT: @throw_oob
; CHECK: ret void
; DEFAULT-NOT: bc.fast
; DEFAULT-NOT: @throw_oob
; DEFAULT: ret void
entry:
  %limit = sub nsw i64 %len, 3
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %more = icmp slt i64 %i, %limit
  br i1 %more, label %body, label %exit
body:
  %idx = add nsw i64 %i, 2
  %bad = icmp uge i64 %idx, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @negative_start(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @negative_start(
; DEFAULT-LABEL: @negative_start(
; CHECK: br i1 %bad, label %oob, label %latch
; CHECK: call void @throw_oob()
; DEFAULT: call void @throw_oob()
entry:
  br label %header
header:
  %i = phi i64 [ -1, %entry ], [ %next, %latch ]
  %more = icmp slt i64 %i, %len
  br i1 %more, label %body, label %exit
body:
  %bad = icmp uge i64 %i, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @wrong_guard(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @wrong_guard(
; DEFAULT-LABEL: @wrong_guard(
; CHECK: br i1 %bad, label %oob, label %latch
; CHECK: call void @throw_oob()
; DEFAULT: call void @throw_oob()
entry:
  %fits = icmp sge i64 %n, %len
  br i1 %fits, label %pre, label %exit
pre:
  br label %header
header:
  %i = phi i64 [ 0, %pre ], [ %next, %latch ]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %exit
body:
  %bad = icmp uge i64 %i, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @wrapping_limit(i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: @wrapping_limit(
; DEFAULT-LABEL: @wrapping_limit(
; CHECK: br i1 %bad, label %oob, label %latch
; CHECK: call void @throw_oob()
; DEFAULT: call void @throw_oob()
entry:
  %limit = sub i64 %len, 3
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %more = icmp slt i64 %i, %limit
  br i1 %more, label %body, label %exit
body:
  %idx = add nsw i64 %i, 2
  %bad = icmp uge i64 %idx, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @guard_offset(i64 %len) gc "cangjie" {
; CHECK-LABEL: @guard_offset(
; DEFAULT-LABEL: @guard_offset(
; CHECK-NOT: @throw_oob
; CHECK: ret void
; DEFAULT-NOT: @throw_oob
; DEFAULT: ret void
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %ahead = add nsw i64 %i, 3
  %more = icmp slt i64 %ahead, %len
  br i1 %more, label %body, label %exit
body:
  %idx = add nsw i64 %i, 2
  %bad = icmp uge i64 %idx, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @wrapping_offset(i64 %len) gc "cangjie" {
; CHECK-LABEL: @wrapping_offset(
; DEFAULT-LABEL: @wrapping_offset(
; CHECK: br i1 %bad, label %oob, label %latch
; DEFAULT: call void @throw_oob()
entry:
  br label %header
header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %ahead = add i64 %i, 3
  %more = icmp slt i64 %ahead, %len
  br i1 %more, label %body, label %exit
body:
  %idx = add nsw i64 %i, 2
  %bad = icmp uge i64 %idx, %len
  br i1 %bad, label %oob, label %latch
latch:
  %next = add i64 %i, 1
  br label %header
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

; A latch comparison constrains the next iteration only.
define void @rotated(i32 %len) gc "cangjie" {
; CHECK-LABEL: @rotated(
; DEFAULT-LABEL: @rotated(
; CHECK-NOT: @throw_oob
; CHECK: ret void
; DEFAULT-NOT: bc.fast
; DEFAULT-NOT: @throw_oob
; DEFAULT: ret void
entry:
  %enter = icmp sgt i32 %len, 0
  br i1 %enter, label %header, label %exit
header:
  %i = phi i32 [ 0, %entry ], [ %next, %latch ]
  %ok = icmp ult i32 %i, %len
  br i1 %ok, label %latch, label %oob
latch:
  %next = add i32 %i, 1
  %again = icmp slt i32 %next, %len
  br i1 %again, label %header, label %exit
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}

define void @unguarded_first_iteration(i32 %len) gc "cangjie" {
; CHECK-LABEL: @unguarded_first_iteration(
; DEFAULT-LABEL: @unguarded_first_iteration(
; CHECK: br i1 %ok, label %latch, label %oob
; CHECK: call void @throw_oob()
; DEFAULT: call void @throw_oob()
entry:
  br label %header
header:
  %i = phi i32 [ 0, %entry ], [ %next, %latch ]
  %ok = icmp ult i32 %i, %len
  br i1 %ok, label %latch, label %oob
latch:
  %next = add i32 %i, 1
  %again = icmp slt i32 %next, %len
  br i1 %again, label %header, label %exit
oob:
  call void @throw_oob()
  unreachable
exit:
  ret void
}
