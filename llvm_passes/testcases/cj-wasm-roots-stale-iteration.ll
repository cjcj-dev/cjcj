; RUN: opt -passes=cj-wasm-roots,verify -S %s -o - | FileCheck %s

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare i1 @collect()

; %p addresses the object loaded by the previous iteration. %cur is live at the
; call, but by then it is the object of this iteration, so publishing it does not
; keep the object of %p alive. That needs a PHI of the bases.

; CHECK-LABEL: define void @previous_iteration(
; CHECK: header:
; CHECK: %p.base = phi ptr addrspace(1) [ %cur, %latch ], [ %first, %entry ]
; CHECK: store ptr addrspace(1) %p.base, ptr
; CHECK: call i1 @collect()
define void @previous_iteration(ptr %slot) gc "cangjie" {
entry:
  %first = load ptr addrspace(1), ptr %slot
  %a = getelementptr i8, ptr addrspace(1) %first, i32 32
  br label %header
header:
  %p = phi ptr addrspace(1) [ %c, %latch ], [ %a, %entry ]
  %cur = load ptr addrspace(1), ptr %slot
  %more = call i1 @collect()
  store i64 0, ptr addrspace(1) %p
  br i1 %more, label %latch, label %exit
latch:
  %c = getelementptr i8, ptr addrspace(1) %cur, i32 32
  br label %header
exit:
  ret void
}

; The same, when the base is itself the cursor of the loop.

; CHECK-LABEL: define void @list_walk(
; CHECK: header:
; CHECK: %p.base = phi ptr addrspace(1) [ %first, %entry ], [ %cur, %link ], [ %cur, %last ]
; CHECK: store ptr addrspace(1) %p.base, ptr
; CHECK: call i1 @collect()
define void @list_walk(ptr addrspace(1) %first) gc "cangjie" {
entry:
  %a = getelementptr i8, ptr addrspace(1) %first, i32 32
  br label %header
header:
  %cur = phi ptr addrspace(1) [ %first, %entry ], [ %next, %link ], [ null, %last ]
  %p = phi ptr addrspace(1) [ %a, %entry ], [ %c, %link ], [ %c, %last ]
  %more = call i1 @collect()
  store i64 0, ptr addrspace(1) %p
  br i1 %more, label %latch, label %exit
latch:
  %c = getelementptr i8, ptr addrspace(1) %cur, i32 32
  %field = getelementptr inbounds i8, ptr addrspace(1) %cur, i32 8
  %next = load ptr addrspace(1), ptr addrspace(1) %field
  %end = icmp eq ptr addrspace(1) %next, null
  br i1 %end, label %last, label %link
link:
  br label %header
last:
  br label %header
exit:
  ret void
}

; A base computed before the loop is the same object in every iteration.

; CHECK-LABEL: define void @loop_invariant(
; CHECK-NOT: .base = phi
; CHECK: store ptr addrspace(1) %first, ptr
; CHECK-NOT: .base = phi
; CHECK: call i1 @collect()
define void @loop_invariant(ptr %slot) gc "cangjie" {
entry:
  %first = load ptr addrspace(1), ptr %slot
  %a = getelementptr i8, ptr addrspace(1) %first, i32 32
  br label %header
header:
  %p = phi ptr addrspace(1) [ %c, %latch ], [ %a, %entry ]
  %more = call i1 @collect()
  store i64 0, ptr addrspace(1) %p
  br i1 %more, label %latch, label %exit
latch:
  %c = getelementptr i8, ptr addrspace(1) %p, i32 8
  br label %header
exit:
  ret void
}
