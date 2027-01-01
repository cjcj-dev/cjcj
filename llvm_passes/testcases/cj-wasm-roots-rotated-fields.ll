; RUN: opt -passes=cj-wasm-roots,verify -S %s | FileCheck %s

; LoopRotate in std.unittest TestProgressCollector.flushChanges leaves two
; non-inbounds field PHIs but no object PHI. Both fields need the same base
; on each edge, not a separate root for the first iteration's object.
target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasip2"

declare i1 @collect()

; CHECK-LABEL: define void @rotated_fields(
; CHECK: header:
; CHECK-NEXT: %[[BASE:.*]] = phi ptr addrspace(1) [ %next, %latch ], [ %first, %entry ]
; CHECK-NEXT: %gep30.i678 = phi ptr addrspace(1)
; CHECK-NEXT: %gep29.i677 = phi ptr addrspace(1)
; CHECK-DAG: store ptr addrspace(1) %[[BASE]], ptr
; CHECK-DAG: store ptr addrspace(1) %gep30.i678, ptr
; CHECK-DAG: store ptr addrspace(1) %gep29.i677, ptr
; CHECK: store i32 3, ptr
; CHECK-NEXT: %more = call i1 @collect()
define void @rotated_fields(ptr %slot) gc "cangjie" {
entry:
  %first = load ptr addrspace(1), ptr %slot
  %a = getelementptr i8, ptr addrspace(1) %first, i32 32
  %b = getelementptr i8, ptr addrspace(1) %first, i32 40
  br label %header

header:
  %gep30.i678 = phi ptr addrspace(1) [ %c, %latch ], [ %a, %entry ]
  %gep29.i677 = phi ptr addrspace(1) [ %d, %latch ], [ %b, %entry ]
  %more = call i1 @collect()
  store i64 0, ptr addrspace(1) %gep29.i677
  store i64 1, ptr addrspace(1) %gep30.i678
  br i1 %more, label %latch, label %exit

latch:
  %next = load ptr addrspace(1), ptr %slot
  %c = getelementptr i8, ptr addrspace(1) %next, i32 32
  %d = getelementptr i8, ptr addrspace(1) %next, i32 40
  br label %header

exit:
  ret void
}
