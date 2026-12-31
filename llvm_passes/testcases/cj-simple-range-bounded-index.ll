; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
; RUN: opt -mtriple=wasm32-unknown-wasi -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -cj-loop-bc-version-max-blocks=1 -S %s | FileCheck %s --check-prefix=BUDGET

declare void @fail(i64) noreturn

; A masked record index plus a field offset. The last valid byte is 1023,
; independent of the trip count. Keep the precise failing index on the slow path.
define void @records(i64 %n, i64 %len, ptr %out) gc "cangjie" {
; CHECK-LABEL: define void @records(
; CHECK: body.bc.fast:
; CHECK: br label %latch.bc.fast
; CHECK: %bc.len = freeze i64 %len
; CHECK: %bc.ok = icmp ult i64 1023, %bc.len
; CHECK: br i1 %bc.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK: body:
; CHECK: br i1 %bad, label %throw, label %latch
; CHECK: call void @fail(i64 %idx)
; BUDGET-LABEL: define void @records(
; BUDGET-NOT: bc.fast
; BUDGET: call void @fail
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %more = icmp slt i64 %i, %n
  br i1 %more, label %body, label %exit
body:
  %slot = and i64 %i, 255
  %base = mul i64 %slot, 4
  %idx = add i64 %base, 3
  %bad = icmp uge i64 %idx, %len
  br i1 %bad, label %throw, label %latch
latch:
  store i64 %idx, ptr %out, align 1
  %next = add i64 %i, 1
  br label %loop
throw:
  call void @fail(i64 %idx)
  unreachable
exit:
  ret void
}

; The index width can differ from the induction variable. Swapped operands,
; unaligned invariant length and a zero-trip path which must skip the load.
define void @table(i64 %n, ptr %lenp, ptr %bytes) gc "cangjie" {
; CHECK-LABEL: define void @table(
; CHECK-NOT: load
; CHECK: br i1 %bc.entered, label %loop.bc.chk, label %loop.bc.slow.ph
; CHECK: body.bc.fast:
; CHECK: br label %latch.bc.fast
; CHECK: loop.bc.chk:
; CHECK: load i32, ptr %lenp, align 1
; CHECK: icmp ult i32 255, %bc.len
; CHECK: br i1 %ok, label %latch, label %throw
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %body, label %exit
body:
  %len = load i32, ptr %lenp, align 1
  %p = getelementptr i8, ptr %bytes, i64 %i
  %b = load i8, ptr %p
  %idx = zext i8 %b to i32
  %ok = icmp ugt i32 %len, %idx
  br i1 %ok, label %latch, label %throw
latch:
  %next = add i64 %i, 1
  br label %loop
throw:
  call void @fail(i64 %i)
  unreachable
exit:
  ret void
}

; Neither a possible unsigned wrap to -1 nor a signed comparison is covered
; by the unsigned maximum guard.
define void @unsafe(i64 %n, i64 %len) gc "cangjie" {
; CHECK-LABEL: define void @unsafe(
; CHECK-NOT: bc.fast
; CHECK: ret void
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %slot = and i64 %i, 255
  %idx = sub i64 %slot, 1
  %ok = icmp ult i64 %idx, %len
  br i1 %ok, label %second, label %throw
second:
  %signed = icmp slt i64 %slot, %len
  br i1 %signed, label %latch, label %throw2
latch:
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, %n
  br i1 %more, label %loop, label %exit
throw:
  call void @fail(i64 %idx)
  unreachable
throw2:
  call void @fail(i64 %slot)
  unreachable
exit:
  ret void
}

; An aliasing store may shrink the length between iterations.
define void @mutable(i64 %n, ptr %lenp, ptr %out) gc "cangjie" {
; CHECK-LABEL: define void @mutable(
; CHECK-NOT: bc.fast
; CHECK: ret void
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %latch]
  %len = load i64, ptr %lenp
  %idx = and i64 %i, 255
  %ok = icmp ult i64 %idx, %len
  br i1 %ok, label %latch, label %throw
latch:
  store i64 0, ptr %out
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, %n
  br i1 %more, label %loop, label %exit
throw:
  call void @fail(i64 %idx)
  unreachable
exit:
  ret void
}
