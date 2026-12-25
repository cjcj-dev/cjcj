; RUN: opt -passes=cj-wasm-roots,verify -S %s | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/wasm32-unknown-wasip2/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/wasm32-unknown-unknown/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/x86_64-unknown-linux-gnu/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s --check-prefix=NATIVE

; The collector only reads root frames, so a slot store or a slot count that is
; already in the frame on every path is not repeated at the next call. During
; every call slots[0..nslots) are still exactly its publication set.

; NATIVE-NOT: __cj_root_top
; NATIVE-NOT: wasm.root

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @collect()
declare void @other()
declare void @use(ptr addrspace(1))
declare ptr addrspace(1) @alloc()
declare ptr addrspace(1) @next(ptr addrspace(1))
declare i1 @more()
declare i32 @personality(...)

; CHECK-LABEL: define void @same_set(
; CHECK: store ptr addrspace(1) %a, ptr
; CHECK: store ptr addrspace(1) %b, ptr
; CHECK: store i32 2, ptr
; CHECK-NEXT: call void @collect()
; CHECK-NEXT: call void @other()
; CHECK-NEXT: call void @collect()
define void @same_set(ptr addrspace(1) %a, ptr addrspace(1) %b) {
  call void @collect()
  call void @other()
  call void @collect()
  %v = load i8, ptr addrspace(1) %a
  store i8 %v, ptr addrspace(1) %b
  ret void
}

; %a dies after the first call. %b keeps slot 1, so only %c moves, to slot 0.
; CHECK-LABEL: define void @keeps_slot(
; CHECK: store i32 3, ptr
; CHECK-NEXT: call void @use(ptr addrspace(1) %a)
; CHECK-NEXT: %[[S:.*]] = getelementptr inbounds {{.*}} ptr %wasm.root.frame, i32 0, i32 3, i32 0
; CHECK-NEXT: store ptr addrspace(1) %c, ptr %[[S]]
; CHECK-NEXT: %[[N:.*]] = getelementptr
; CHECK-NEXT: store i32 2, ptr %[[N]]
; CHECK-NEXT: call void @collect()
define void @keeps_slot(ptr addrspace(1) %a, ptr addrspace(1) %b, ptr addrspace(1) %c) {
  call void @use(ptr addrspace(1) %a)
  call void @collect()
  %v = load i8, ptr addrspace(1) %b
  store i8 %v, ptr addrspace(1) %c
  ret void
}

; Each iteration computes a new %cur: its slot must be written again, although
; the previous iteration left "%cur" there.
; CHECK-LABEL: define void @loop_new_value(
; CHECK: loop:
; CHECK-NEXT: %cur = phi
; CHECK: store ptr addrspace(1) %cur, ptr
; CHECK: call i1 @more()
; CHECK-NEXT: %n = call ptr addrspace(1) @next(
; CHECK-NEXT: br i1
define void @loop_new_value(ptr addrspace(1) %a) {
entry:
  br label %loop
loop:
  %cur = phi ptr addrspace(1) [ %a, %entry ], [ %n, %loop ]
  %c = call i1 @more()
  %n = call ptr addrspace(1) @next(ptr addrspace(1) %cur)
  br i1 %c, label %loop, label %exit
exit:
  ret void
}

; The value is defined by a call inside the loop.
; CHECK-LABEL: define void @loop_new_object(
; CHECK: loop:
; CHECK: %o = call ptr addrspace(1) @alloc()
; CHECK: store ptr addrspace(1) %o, ptr
; CHECK: store i32 1, ptr
; CHECK-NEXT: call void @collect()
; CHECK-NEXT: call void @use(ptr addrspace(1) %o)
define void @loop_new_object() {
entry:
  br label %loop
loop:
  %o = call ptr addrspace(1) @alloc()
  call void @collect()
  call void @use(ptr addrspace(1) %o)
  %c = call i1 @more()
  br i1 %c, label %loop, label %exit
exit:
  ret void
}

; A loop-invariant set published before the loop is not stored in the loop.
; CHECK-LABEL: define void @loop_invariant(
; CHECK: call void @collect()
; CHECK-NEXT: br label %loop
; CHECK: loop:
; CHECK-NEXT: %c = call i1 @more()
; CHECK-NEXT: br i1
define void @loop_invariant(ptr addrspace(1) %a) {
entry:
  call void @collect()
  br label %loop
loop:
  %c = call i1 @more()
  br i1 %c, label %loop, label %exit
exit:
  %v = load volatile i8, ptr addrspace(1) %a
  ret void
}

; Published on one arm only: the join must publish.
; CHECK-LABEL: define void @join_one_arm(
; CHECK: join:
; CHECK-NEXT: %[[S:.*]] = getelementptr inbounds {{.*}} ptr %wasm.root.frame, i32 0, i32 3, i32 0
; CHECK-NEXT: store ptr addrspace(1) %a, ptr %[[S]]
; CHECK-NEXT: %[[N:.*]] = getelementptr
; CHECK-NEXT: store i32 1, ptr %[[N]]
; CHECK-NEXT: call void @other()
define void @join_one_arm(ptr addrspace(1) %a, i1 %c) {
entry:
  br i1 %c, label %arm, label %join
arm:
  call void @collect()
  br label %join
join:
  call void @other()
  %v = load volatile i8, ptr addrspace(1) %a
  ret void
}

; Published on both arms: the join has nothing to add.
; CHECK-LABEL: define void @join_both_arms(
; CHECK: join:
; CHECK-NEXT: call void @other()
define void @join_both_arms(ptr addrspace(1) %a, i1 %c) {
entry:
  br i1 %c, label %left, label %right
left:
  call void @collect()
  br label %join
right:
  call void @use(ptr addrspace(1) %a)
  br label %join
join:
  call void @other()
  %v = load volatile i8, ptr addrspace(1) %a
  ret void
}

; A throwing callee leaves the frame as the invoke published it. The handler
; relinks the frame and needs no other store.
; CHECK-LABEL: define void @unwind(
; CHECK: store ptr addrspace(1) %a, ptr
; CHECK: store i32 1, ptr
; CHECK-NEXT: invoke void @collect()
; CHECK: lpad:
; CHECK-NEXT: landingpad
; CHECK-NEXT: cleanup
; CHECK-NEXT: store ptr %wasm.root.frame, ptr @__cj_root_top
; CHECK-NEXT: call void @other()
define void @unwind(ptr addrspace(1) %a) personality ptr @personality {
entry:
  invoke void @collect() to label %ok unwind label %lpad
ok:
  ret void
lpad:
  %lp = landingpad { ptr, i32 } cleanup
  call void @other()
  %v = load volatile i8, ptr addrspace(1) %a
  ret void
}
