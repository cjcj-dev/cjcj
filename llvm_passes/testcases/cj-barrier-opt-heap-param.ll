; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; Verify post-PEA interprocedural managed-heap provenance (!cj.heap.slot)
; across local function parameters and exact return values, and fail-closed
; behavior for PEA stack-promoted allocas, @local allocations, external/indirect
; functions, !untrusted_ref values, record_mut, and ungrounded dead cycles.
target triple = "x86_64-unknown-linux-gnu"

@TypeInfo = external global i8
@GTable = internal global [1 x ptr] [ptr @addr_taken_helper]

declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare ptr addrspace(1) @llvm.cj.malloc.local.object(ptr, i32)
declare ptr addrspace(1) @CJ_MCC_NewLocalObject(ptr, i32)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)

; 1. Positive: internal helper called only with managed heap allocation.
define internal ptr addrspace(1) @read_heap_param(ptr addrspace(1) %obj, ptr addrspace(1) %val) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @read_heap_param(
; CHECK: @llvm.cj.gcread.ref({{.*}}), !cj.heap.slot ![[EMPTY:[0-9]+]]
; CHECK: @llvm.cj.gcwrite.ref({{.*}}), !cj.heap.slot ![[EMPTY]]
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %val, ptr addrspace(1) %obj, ptr addrspace(1) %f, i32 1)
  ret ptr addrspace(1) %r
}

; 2. A heap first argument cannot prove the recursive field value is on heap.
define internal ptr addrspace(1) @walk_heap_list(ptr addrspace(1) %node, i1 %cont) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @walk_heap_list(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: br i1
entry:
  %f = getelementptr inbounds i8, ptr addrspace(1) %node, i64 8
  %next = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %node, ptr addrspace(1) %f)
  br i1 %cont, label %rec, label %done
rec:
  %res = call ptr addrspace(1) @walk_heap_list(ptr addrspace(1) %next, i1 false)
  ret ptr addrspace(1) %res
done:
  ret ptr addrspace(1) %next
}

; 3. Positive: exact-definition factory returning a heap allocation propagates to caller.
define ptr addrspace(1) @make_heap_node() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  ret ptr addrspace(1) %o
}

define ptr addrspace(1) @caller_uses_factory(ptr addrspace(1) %val) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @caller_uses_factory(
; CHECK: call ptr addrspace(1) @make_heap_node()
; CHECK: @llvm.cj.gcread.ref({{.*}}), !cj.heap.slot ![[EMPTY]]
  %o = call ptr addrspace(1) @make_heap_node()
  %f = getelementptr inbounds i8, ptr addrspace(1) %o, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %o, ptr addrspace(1) %f)
  %x = call ptr addrspace(1) @read_heap_param(ptr addrspace(1) %o, ptr addrspace(1) %val)
  %y = call ptr addrspace(1) @walk_heap_list(ptr addrspace(1) %o, i1 true)
  ret ptr addrspace(1) %r
}

; 4. Negative (fail-closed): PEA stack-promoted alloca passed to internal helper.
define internal ptr addrspace(1) @pea_mixed_helper(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @pea_mixed_helper(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

define void @caller_passes_pea_stack() gc "cangjie" {
  %heap = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %r1 = call ptr addrspace(1) @pea_mixed_helper(ptr addrspace(1) %heap)
  %stk = alloca [24 x i8], align 8
  %stk_as1 = addrspacecast ptr %stk to ptr addrspace(1)
  %r2 = call ptr addrspace(1) @pea_mixed_helper(ptr addrspace(1) %stk_as1)
  ret void
}

; 5. Negative (fail-closed): @local allocation passed to internal helper.
define internal ptr addrspace(1) @local_alloc_helper(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @local_alloc_helper(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

define void @caller_passes_local() gc "cangjie" {
  %loc1 = call ptr addrspace(1) @llvm.cj.malloc.local.object(ptr @TypeInfo, i32 24)
  %r1 = call ptr addrspace(1) @local_alloc_helper(ptr addrspace(1) %loc1)
  %loc2 = call ptr addrspace(1) @CJ_MCC_NewLocalObject(ptr @TypeInfo, i32 24)
  %r2 = call ptr addrspace(1) @local_alloc_helper(ptr addrspace(1) %loc2)
  ret void
}

; 6. Negative (fail-closed): external linkage function param cannot be assumed heap.
define ptr addrspace(1) @external_param_fail_closed(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @external_param_fail_closed(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

; 7. Negative (fail-closed): address-taken internal function (stored in @GTable).
define internal ptr addrspace(1) @addr_taken_helper(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @addr_taken_helper(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

define void @caller_of_addr_taken() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %r = call ptr addrspace(1) @addr_taken_helper(ptr addrspace(1) %o)
  ret void
}

; 8. Negative (fail-closed): !untrusted_ref (Option/Enum niche) passed to helper.
define internal ptr addrspace(1) @untrusted_helper(ptr addrspace(1) %obj) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @untrusted_helper(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

define void @caller_passes_untrusted() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %f = getelementptr inbounds i8, ptr addrspace(1) %o, i64 8
  %opt = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %o, ptr addrspace(1) %f), !untrusted_ref !0
  %r = call ptr addrspace(1) @untrusted_helper(ptr addrspace(1) %opt)
  ret void
}

; 9. Negative (fail-closed): dead ungrounded cycle must not self-justify.
define internal ptr addrspace(1) @dead_cycle_a(ptr addrspace(1) %p) gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @dead_cycle_a(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %p, ptr addrspace(1) %f)
  %q = call ptr addrspace(1) @dead_cycle_b(ptr addrspace(1) %p)
  ret ptr addrspace(1) %r
}

define internal ptr addrspace(1) @dead_cycle_b(ptr addrspace(1) %p) gc "cangjie" {
  %q = call ptr addrspace(1) @dead_cycle_a(ptr addrspace(1) %p)
  ret ptr addrspace(1) %q
}

; 10. Negative (fail-closed): record_mut this param stays fail-closed.
define internal ptr addrspace(1) @record_mut_helper(ptr addrspace(1) %this) #0 gc "cangjie" {
; CHECK-LABEL: define internal ptr addrspace(1) @record_mut_helper(
; CHECK: @llvm.cj.gcread.ref(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %f = getelementptr inbounds i8, ptr addrspace(1) %this, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %this, ptr addrspace(1) %f)
  ret ptr addrspace(1) %r
}

define void @caller_record_mut() gc "cangjie" {
  %o = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %r = call ptr addrspace(1) @record_mut_helper(ptr addrspace(1) %o)
  ret void
}

declare void @llvm.memset.p0.i64(ptr nocapture writeonly, i8, i64, i1 immarg)
declare void @escape_ptr(ptr)

; 11. Positive: dynamic inbounds AS1 GEP (RawArray indexing) on proven heap base.
define ptr addrspace(1) @dynamic_rawarray_gep_heap(i64 %idx, ptr addrspace(1) %val) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @dynamic_rawarray_gep_heap(
; CHECK: load ptr addrspace(1), ptr addrspace(1) %elem, align 8, !cj.heap.slot ![[EMPTY]]
; CHECK: @llvm.cj.gcwrite.ref({{.*}}), !cj.heap.slot ![[EMPTY]]
  %arr = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 64)
  %off = shl i64 %idx, 3
  %off2 = add i64 %off, 16
  %elem = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 %off2
  %r = load ptr addrspace(1), ptr addrspace(1) %elem, align 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %val, ptr addrspace(1) %arr, ptr addrspace(1) %elem, i32 1)
  ret ptr addrspace(1) %r
}

; 12. Positive: unescaped AS0 alloca storing a proven heap ref propagates to reload.
define ptr addrspace(1) @unescaped_alloca_heap_slot(i64 %idx) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @unescaped_alloca_heap_slot(
; CHECK: load ptr addrspace(1), ptr addrspace(1) %elem, align 8, !cj.heap.slot ![[EMPTY]]
entry:
  %box = alloca [24 x i8], align 8
  call void @llvm.memset.p0.i64(ptr %box, i8 0, i64 24, i1 false)
  %arr = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 64)
  store ptr addrspace(1) %arr, ptr %box, align 8
  br label %body
body:
  %reloaded = load ptr addrspace(1), ptr %box, align 8
  %elem = getelementptr inbounds i8, ptr addrspace(1) %reloaded, i64 %idx
  %r = load ptr addrspace(1), ptr addrspace(1) %elem, align 8
  ret ptr addrspace(1) %r
}

; 13. Negative (fail-closed): escaped AS0 alloca must not propagate heap provenance.
define ptr addrspace(1) @escaped_alloca_fail_closed(i64 %idx) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @escaped_alloca_fail_closed(
; CHECK: load ptr addrspace(1), ptr addrspace(1) %elem, align 8
; CHECK-NOT: !cj.heap.slot
; CHECK: ret ptr addrspace(1)
  %box = alloca [24 x i8], align 8
  %arr = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 64)
  store ptr addrspace(1) %arr, ptr %box, align 8
  call void @escape_ptr(ptr %box)
  %reloaded = load ptr addrspace(1), ptr %box, align 8
  %elem = getelementptr inbounds i8, ptr addrspace(1) %reloaded, i64 %idx
  %r = load ptr addrspace(1), ptr addrspace(1) %elem, align 8
  ret ptr addrspace(1) %r
}

attributes #0 = { "record_mut" }
!0 = !{}
