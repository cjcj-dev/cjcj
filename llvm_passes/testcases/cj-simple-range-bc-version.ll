; RUN: opt -passes='loop-simplify,cj-simple-range-analysis,verify' -S %s | FileCheck %s
; Verify generalized loop bounds-check versioning:
; 1) Affine IV + K and IV - 1 indices with overflow-safe uadd.with.overflow guard
; 2) Signed bounds checks (ArrayList/String: i >= 0 && i < size) with sadd.with.overflow
; 3) Inclusive SLE loop with LatchLimit != INT_MAX finite guard
; 4) Early-exit search loop preserving break/return exit and updating PHIs
; 5) Negative: optsize suppresses versioning
; 9) Duplicate switch edges from exiting block to preserved exit block
; 10) Unreachable block created by range folding pruned before loop versioning
target triple = "x86_64-unknown-linux-gnu"

declare void @throw_oob() noreturn

; 1. Affine IV + 2 and IV - 1 bounds checks.
define i64 @affine_offset_loop(ptr %arr, i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @affine_offset_loop(
; CHECK: call { i64, i1 } @llvm.uadd.with.overflow.i64(
; CHECK: br i1 %bc.all.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK: loop.bc.fast:
; CHECK: br label %check2.bc.fast
; CHECK: check2.bc.fast:
; CHECK: br label %latch.bc.fast
; CHECK: ret i64
entry:
  %enter = icmp sgt i64 %n, 1
  br i1 %enter, label %loop, label %exit

loop:
  %i = phi i64 [ 1, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %im1 = sub i64 %i, 1
  %ok1 = icmp ult i64 %im1, %len
  br i1 %ok1, label %check2, label %oob1

check2:
  %ip2 = add i64 %i, 2
  %ok2 = icmp ult i64 %ip2, %len
  br i1 %ok2, label %latch, label %oob2

latch:
  %p1 = getelementptr inbounds i64, ptr %arr, i64 %im1
  %v1 = load i64, ptr %p1, align 8
  %p2 = getelementptr inbounds i64, ptr %arr, i64 %ip2
  %v2 = load i64, ptr %p2, align 8
  %s1 = add i64 %sum, %v1
  %sum2 = add i64 %s1, %v2
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %exit

oob1:
  call void @throw_oob()
  unreachable

oob2:
  call void @throw_oob()
  unreachable

exit:
  %res = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  ret i64 %res
}

; 2. Signed ArrayList/String-style bounds checks: (i >= 0) && (i < size).
define i64 @signed_arraylist_loop(ptr %arr, i64 %size, i64 %start, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @signed_arraylist_loop(
; CHECK: @llvm.sadd.with.overflow.i64(
; CHECK: br i1 %bc.all.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK: loop.bc.fast:
; CHECK: br label %check_hi.bc.fast
; CHECK: check_hi.bc.fast:
; CHECK: br label %latch.bc.fast
; CHECK: ret i64
entry:
  %enter = icmp slt i64 %start, %n
  br i1 %enter, label %loop, label %exit

loop:
  %i = phi i64 [ %start, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %ge0 = icmp sge i64 %i, 0
  br i1 %ge0, label %check_hi, label %oob1

check_hi:
  %lt_sz = icmp slt i64 %i, %size
  br i1 %lt_sz, label %latch, label %oob2

latch:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  %sum2 = add i64 %sum, %v
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %exit

oob1:
  call void @throw_oob()
  unreachable

oob2:
  call void @throw_oob()
  unreachable

exit:
  %res = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  ret i64 %res
}

; 3. Inclusive SLE loop (for i in 0..=n): must check n != INT64_MAX.
define i64 @inclusive_sle_loop(ptr %arr, i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @inclusive_sle_loop(
; CHECK: %bc.finite = icmp ne i64 %bc.llimit, 9223372036854775807
; CHECK: br i1 %bc.fok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
entry:
  %enter = icmp sge i64 %n, 0
  br i1 %enter, label %loop, label %exit

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %ok = icmp ult i64 %i, %len
  br i1 %ok, label %latch, label %oob

latch:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  %sum2 = add i64 %sum, %v
  %next = add i64 %i, 1
  %cond = icmp sle i64 %next, %n
  br i1 %cond, label %loop, label %exit

oob:
  call void @throw_oob()
  unreachable

exit:
  %res = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  ret i64 %res
}

; 4. Early-exit linear search loop (like String/Array indexOf).
define i64 @early_exit_search_loop(ptr %arr, i64 %len, i64 %n, i64 %target) gc "cangjie" {
; CHECK-LABEL: define i64 @early_exit_search_loop(
; CHECK: br i1 %bc.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK: found:
; CHECK: phi i64 [ %i, %body ], [ %i.bc.fast, %body.bc.fast ]
entry:
  %enter = icmp sgt i64 %n, 0
  br i1 %enter, label %loop, label %notfound

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %ok = icmp ult i64 %i, %len
  br i1 %ok, label %body, label %oob

body:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  %hit = icmp eq i64 %v, %target
  br i1 %hit, label %found, label %latch

latch:
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %notfound

found:
  %found_idx = phi i64 [ %i, %body ]
  ret i64 %found_idx

oob:
  call void @throw_oob()
  unreachable

notfound:
  ret i64 -1
}

declare { i64, i1 } @llvm.sadd.with.overflow.i64(i64, i64)
declare void @mutate_list(ptr addrspace(1))

; 6. Unrotated while-loop (header exit + unconditional latch) with hoisted
;    dereferenceable Array.len load and 2-step affine (IV + off) + 2 + sadd.ov.
define i64 @unrotated_affine_hoisted_len(ptr readonly dereferenceable(24) %arr_hdr, ptr %data, i64 %n, i64 %off) gc "cangjie" {
; CHECK-LABEL: define i64 @unrotated_affine_hoisted_len(
; CHECK: %bc.entered = icmp slt i64 0, %bc.enter.lim
; CHECK: br i1 %bc.entered, label %header.bc.chk, label %header.bc.slow.ph
; CHECK: body.bc.fast:
; CHECK: br label %latch.bc.fast
; CHECK: header.bc.chk:
; CHECK: %len_ptr.bc.hoist = getelementptr i8, ptr %arr_hdr, i64 16
; CHECK: load i64, ptr {{.*}}.bc.hoist
; CHECK: @llvm.uadd.with.overflow.i64(
; CHECK: br i1 %bc.ok, label %header.bc.slow.ph.bc.fast, label %header.bc.slow.ph
entry:
  br label %header

header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit

body:
  %len_ptr = getelementptr inbounds i8, ptr %arr_hdr, i64 16
  %len = load i64, ptr %len_ptr, align 8
  %s1 = call { i64, i1 } @llvm.sadd.with.overflow.i64(i64 %i, i64 %off)
  %idx1 = extractvalue { i64, i1 } %s1, 0
  %idx2 = add i64 %idx1, 2
  %ok = icmp ult i64 %idx2, %len
  br i1 %ok, label %latch, label %oob

latch:
  %p = getelementptr inbounds i64, ptr %data, i64 %idx2
  %v = load i64, ptr %p, align 8
  %sum2 = add i64 %sum, %v
  %step = call { i64, i1 } @llvm.sadd.with.overflow.i64(i64 %i, i64 1)
  %next = extractvalue { i64, i1 } %step, 0
  br label %header

oob:
  call void @throw_oob()
  unreachable

exit:
  ret i64 %sum
}

; 7. Unrotated loop with two non-speculatable AS1 ArrayList mySize loads:
;    short-circuits Check 0 before loading Check 1's bound.
define i64 @unrotated_chained_arraylist_bounds(ptr addrspace(1) nonnull %xs, ptr addrspace(1) nonnull %ys, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @unrotated_chained_arraylist_bounds(
; CHECK: %bc.entered = icmp slt i64 0, %bc.enter.lim
; CHECK: br i1 %bc.entered, label %header.bc.chk, label %header.bc.slow.ph
; CHECK: header.bc.chk:
; CHECK: %sz1.bc.hoist = load i64, ptr addrspace(1)
; CHECK: br i1 %bc.ok, label %header.bc.chk1, label %header.bc.slow.ph
; CHECK: header.bc.chk1:
; CHECK: %sz2.bc.hoist = load i64, ptr addrspace(1)
; CHECK: br i1 %bc.ok{{[0-9]*}}, label %header.bc.slow.ph.bc.fast, label %header.bc.slow.ph
entry:
  br label %header

header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %acc = phi i64 [ 0, %entry ], [ %acc2, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %chk1, label %exit

chk1:
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %xs, i64 32
  %sz1 = load i64, ptr addrspace(1) %p1, align 8
  %ok1 = icmp ult i64 %i, %sz1
  br i1 %ok1, label %chk2, label %oob1

chk2:
  %p2 = getelementptr inbounds i8, ptr addrspace(1) %ys, i64 32
  %sz2 = load i64, ptr addrspace(1) %p2, align 8
  %ok2 = icmp ult i64 %i, %sz2
  br i1 %ok2, label %latch, label %oob2

latch:
  %acc2 = add i64 %acc, %i
  %next = add i64 %i, 1
  br label %header

oob1:
  call void @throw_oob()
  unreachable

oob2:
  call void @throw_oob()
  unreachable

exit:
  ret i64 %acc
}

; 8. Negative (fail-closed): mutating call inside loop prevents hoisting mySize.
define i64 @mutating_call_blocks_bound_hoist(ptr addrspace(1) nonnull %xs, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @mutating_call_blocks_bound_hoist(
; CHECK-NOT: bc.fast
entry:
  br label %header

header:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %cond = icmp slt i64 %i, %n
  br i1 %cond, label %body, label %exit

body:
  call void @mutate_list(ptr addrspace(1) %xs)
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %xs, i64 32
  %sz1 = load i64, ptr addrspace(1) %p1, align 8
  %ok1 = icmp ult i64 %i, %sz1
  br i1 %ok1, label %latch, label %oob

latch:
  %next = add i64 %i, 1
  br label %header

oob:
  call void @throw_oob()
  unreachable

exit:
  ret i64 %i
}

; 5. Negative: optsize function must NOT version loops.
define i64 @optsize_no_version(ptr %arr, i64 %len, i64 %n) optsize gc "cangjie" {
; CHECK-LABEL: define i64 @optsize_no_version(
; CHECK-NOT: bc.fast
entry:
  %enter = icmp sgt i64 %n, 0
  br i1 %enter, label %loop, label %exit

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %ok = icmp ult i64 %i, %len
  br i1 %ok, label %latch, label %oob

latch:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  %sum2 = add i64 %sum, %v
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %exit

oob:
  call void @throw_oob()
  unreachable

exit:
  %res = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  ret i64 %res
}

; 9. Duplicate switch edges from an exiting block to a preserved exit block:
;    every matching PHI incoming entry must be duplicated for the fast clone.
define i64 @switch_duplicate_exit_edges(ptr %arr, i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @switch_duplicate_exit_edges(
; CHECK: br i1 %bc.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK: found:
; CHECK: phi i64 [ %i, %body ], [ %i, %body ], [ %i.bc.fast, %body.bc.fast ], [ %i.bc.fast, %body.bc.fast ]
entry:
  %enter = icmp sgt i64 %n, 0
  br i1 %enter, label %loop, label %notfound

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %ok = icmp ult i64 %i, %len
  br i1 %ok, label %body, label %oob

body:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  switch i64 %v, label %latch [
    i64 10, label %found
    i64 13, label %found
  ]

latch:
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %notfound

found:
  %found_idx = phi i64 [ %i, %body ], [ %i, %body ]
  ret i64 %found_idx

oob:
  call void @throw_oob()
  unreachable

notfound:
  ret i64 -1
}

; 10. Branch jump-threaded by range analysis makes %mid and %dead_branch
;     unreachable inside a candidate loop while still referenced by %latch's
;     PHI; dead blocks must be pruned before loop cloning so the fast clone
;     passes IR verification.
define i64 @folded_dead_pred_before_versioning(ptr %arr, i64 %len, i64 %n) gc "cangjie" {
; CHECK-LABEL: define i64 @folded_dead_pred_before_versioning(
; CHECK: br i1 %bc.ok, label %loop.bc.slow.ph.bc.fast, label %loop.bc.slow.ph
; CHECK-NOT: dead_branch
entry:
  %enter = icmp sgt i64 %n, 0
  br i1 %enter, label %loop, label %exit

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %sum = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  %ok = icmp ult i64 %i, %len
  br i1 %ok, label %body, label %oob

body:
  %p = getelementptr inbounds i64, ptr %arr, i64 %i
  %v = load i64, ptr %p, align 8
  %gt10 = icmp sgt i64 %v, 10
  br i1 %gt10, label %mid, label %alt

mid:
  %gt0 = icmp sgt i64 %v, 0
  br i1 %gt0, label %latch, label %dead_branch

dead_branch:
  br label %latch

alt:
  br label %latch

latch:
  %picked = phi i64 [ %v, %mid ], [ 99, %dead_branch ], [ 0, %alt ]
  %sum2 = add i64 %sum, %picked
  %next = add i64 %i, 1
  %cond = icmp slt i64 %next, %n
  br i1 %cond, label %loop, label %exit

oob:
  call void @throw_oob()
  unreachable

exit:
  %res = phi i64 [ 0, %entry ], [ %sum2, %latch ]
  ret i64 %res
}
