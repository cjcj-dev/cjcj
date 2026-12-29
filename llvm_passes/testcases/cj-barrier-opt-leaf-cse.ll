; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; Verify gcread.ref CSE across pure/readonly gc-leaf-function calls and known
; runtime metadata queries, while staying fail-closed for non-leaf calls,
; mutating leaf calls, safepoint calls, and potentially aliasing writes.
target triple = "x86_64-unknown-linux-gnu"

declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare ptr @CJ_MCC_GetMTable(ptr, ptr) #0
declare ptr @CJ_MCC_GetMTableAndOuterTI(ptr, ptr, i64, ptr) #0
declare i1 @CJ_MCC_IsSubType(ptr, ptr) #0
declare i64 @readonly_leaf_query(ptr) #1
declare i64 @readonly_nonleaf_query(ptr) #2
declare void @mutating_leaf(ptr addrspace(1)) #0
declare void @safepoint_poll() #3

; 1. Positive: CSE across CJ_MCC_GetMTable, CJ_MCC_IsSubType, and readonly gc-leaf.
define i1 @cse_across_runtime_queries(ptr addrspace(1) %obj, ptr %ti, ptr %itf) gc "cangjie" {
; CHECK-LABEL: define i1 @cse_across_runtime_queries(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @CJ_MCC_GetMTable(
; CHECK: @CJ_MCC_IsSubType(
; CHECK: @readonly_leaf_query(
; CHECK-NOT: @llvm.cj.gcread.ref(
; CHECK: %eq = icmp eq ptr addrspace(1) %r1, %r1
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
  %sub = call i1 @CJ_MCC_IsSubType(ptr %ti, ptr %itf)
  %q = call i64 @readonly_leaf_query(ptr %mt)
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 2. Positive: CSE across CJ_MCC_GetMTableAndOuterTI writing to AS0 alloca out-param.
define i1 @cse_across_mtable_and_outer_ti(ptr addrspace(1) %obj, ptr %ti, ptr %itf) gc "cangjie" {
; CHECK-LABEL: define i1 @cse_across_mtable_and_outer_ti(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @CJ_MCC_GetMTableAndOuterTI(
; CHECK-NOT: @llvm.cj.gcread.ref(
; CHECK: %eq = icmp eq ptr addrspace(1) %r1, %r1
  %out = alloca ptr, align 8
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %mt = call ptr @CJ_MCC_GetMTableAndOuterTI(ptr %ti, ptr %itf, i64 0, ptr %out)
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

; 3. Positive: CSE across AS0 stack store when gcread.ref has !cj.heap.slot.
define i1 @cse_across_stack_store_with_heap_slot(ptr %ti) gc "cangjie" {
  %obj = call ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 24)
; CHECK-LABEL: define i1 @cse_across_stack_store_with_heap_slot(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: store i64 42, ptr %tmp
; CHECK-NOT: @llvm.cj.gcread.ref(
; CHECK: %eq = icmp eq ptr addrspace(1) %r1, %r1
  %tmp = alloca i64, align 8
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f), !cj.heap.slot !0
  store i64 42, ptr %tmp, align 8
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f), !cj.heap.slot !0
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 4. Negative: readonly call WITHOUT gc-leaf-function can safepoint -> must NOT CSE.
define i1 @no_cse_across_readonly_nonleaf(ptr addrspace(1) %obj, ptr %p) gc "cangjie" {
; CHECK-LABEL: define i1 @no_cse_across_readonly_nonleaf(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @readonly_nonleaf_query(
; CHECK: %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %q = call i64 @readonly_nonleaf_query(ptr %p)
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 5. Negative: mutating gc-leaf-function -> must NOT CSE.
define i1 @no_cse_across_mutating_leaf(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define i1 @no_cse_across_mutating_leaf(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @mutating_leaf(
; CHECK: %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  call void @mutating_leaf(ptr addrspace(1) %obj)
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 6. Negative: gc-safepoint call -> must NOT CSE.
define i1 @no_cse_across_safepoint(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define i1 @no_cse_across_safepoint(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @safepoint_poll()
; CHECK: %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  call void @safepoint_poll()
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 7. Negative: CJ_MCC_GetMTableAndOuterTI with non-alloca out-param -> must NOT CSE.
define i1 @no_cse_mtable_nonalloca_out(ptr addrspace(1) %obj, ptr %ti, ptr %itf, ptr %out) gc "cangjie" {
; CHECK-LABEL: define i1 @no_cse_mtable_nonalloca_out(
; CHECK: %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK: @CJ_MCC_GetMTableAndOuterTI(
; CHECK: %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %mt = call ptr @CJ_MCC_GetMTableAndOuterTI(ptr %ti, ptr %itf, i64 0, ptr %out)
  %r2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)

; 8. Positive: native managed AS1 load CSE across CJ_MCC_GetMTable and readonly leaf.
define i1 @cse_native_as1_load_across_leaf(ptr addrspace(1) %obj, ptr %ti, ptr %itf) gc "cangjie" {
; CHECK-LABEL: define i1 @cse_native_as1_load_across_leaf(
; CHECK: %r1 = load ptr addrspace(1), ptr addrspace(1) %f, align 8
; CHECK: @CJ_MCC_GetMTable(
; CHECK: @readonly_leaf_query(
; CHECK-NOT: load ptr addrspace(1)
; CHECK: %eq = icmp eq ptr addrspace(1) %r1, %r1
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r1 = load ptr addrspace(1), ptr addrspace(1) %f, align 8
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
  %q = call i64 @readonly_leaf_query(ptr %mt)
  %r2 = load ptr addrspace(1), ptr addrspace(1) %f, align 8
  %eq = icmp eq ptr addrspace(1) %r1, %r2
  ret i1 %eq
}

; 9. Positive: strong gcwrite.ref forwards to native managed AS1 load across leaf query.
define ptr addrspace(1) @forward_strong_gcwrite_to_native_load(ptr addrspace(1) %obj, ptr addrspace(1) %val, ptr %ti, ptr %itf) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @forward_strong_gcwrite_to_native_load(
; CHECK: @llvm.cj.gcwrite.ref(
; CHECK: @CJ_MCC_IsSubType(
; CHECK-NOT: load ptr addrspace(1)
; CHECK: ret ptr addrspace(1) %val
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %val, ptr addrspace(1) %obj, ptr addrspace(1) %f, i32 1)
  %sub = call i1 @CJ_MCC_IsSubType(ptr %ti, ptr %itf)
  %r = load ptr addrspace(1), ptr addrspace(1) %f, align 8
  ret ptr addrspace(1) %r
}

; 10. Negative: weak (NoKeepAlive=2) gcwrite.ref must NOT forward to native AS1 load.
define ptr addrspace(1) @no_forward_weak_gcwrite_to_native_load(ptr addrspace(1) %obj, ptr addrspace(1) %val) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @no_forward_weak_gcwrite_to_native_load(
; CHECK: @llvm.cj.gcwrite.ref(
; CHECK: %r = load ptr addrspace(1), ptr addrspace(1) %f, align 8
; CHECK: ret ptr addrspace(1) %r
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %val, ptr addrspace(1) %obj, ptr addrspace(1) %f, i32 2)
  %r = load ptr addrspace(1), ptr addrspace(1) %f, align 8
  ret ptr addrspace(1) %r
}

attributes #0 = { "gc-leaf-function" }
attributes #1 = { "gc-leaf-function" memory(read) }
attributes #2 = { memory(read) }
attributes #3 = { "gc-leaf-function" "gc-safepoint" memory(read) }
!0 = !{}
