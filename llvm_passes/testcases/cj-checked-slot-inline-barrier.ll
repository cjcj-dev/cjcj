; RUN: opt -passes='cangjie-o2,cj-ir-verify<post-statepoint>,verify' -S %s | FileCheck %s --check-prefix=IR
; RUN: opt -passes='cangjie-o2' %s | llc -mtriple=x86_64-unknown-linux-gnu -O2 -frame-pointer=all -filetype=asm -o - | FileCheck %s --check-prefix=X64
; RUN: opt -passes='cangjie-o2' %s | llc -mtriple=x86_64-unknown-linux-gnu -O0 -frame-pointer=all -filetype=obj -o /dev/null
; RUN: opt -passes='cangjie-o2' %s | llc -mtriple=aarch64-unknown-linux-gnu -O2 -frame-pointer=all -filetype=asm -o - | FileCheck %s --check-prefix=A64
; RUN: opt -passes='cangjie-o2' %s | llc -mtriple=aarch64-unknown-linux-gnu -O0 -frame-pointer=all -filetype=obj -o /dev/null

; Regression test for Track 1 (ZGC read-barrier inlining coverage):
; Dependent field reads/writes through loaded references must:
;  1. Shield the read producer with @llvm.strip.invariant.group.p1 so LLVM's
;     CJBarrierLowering NEVER inherits heap provenance from the source slot
;     (soundness for native/rodata string-literal referents),
;  2. Emit the inline runtime ZGC reservation check + 3-instruction ZGC load
;     fast path (CJ_MCC_LoadBarrierOnOopFieldPreloaded slow path), sharing one
;     domain check across fields of the same loaded object, instead of an
;     unconditional out-of-line CJ_MCC_ReadRefField call.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@root = external global ptr addrspace(1)
@ti = external global i8
@gstruct = external global { ptr addrspace(1) }

declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1), ptr addrspace(1), i32)
declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @use_ptr(ptr addrspace(1)) gc "cangjie"

; 1. Two fields read from a static root: single runtime range check + inline
;    ZGC load fast path + epoch mask reuse.
; IR-LABEL: define ptr addrspace(1) @from_static_two_fields()
; IR: %[[OBJ:.*]] = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr {{(nonnull )?}}@root)
; IR-NEXT: %[[CHK:.*]] = call ptr addrspace(1) @llvm.strip.invariant.group.p1(ptr addrspace(1) %[[OBJ]])
; IR: load ptr addrspace(1), ptr addrspace(1)
; IR: load ptr addrspace(1), ptr addrspace(1)
; IR-NOT: @CJ_MCC_ReadRefField
;
; X64-LABEL: from_static_two_fields:
; X64: g_cjHeapRangeStart
; X64: g_cjHeapRangeEnd
; X64: testq
; X64: shrq $16,
; X64: __cj_heap_range_scan_slow
; X64: CJ_MCC_LoadBarrierOnOopFieldPreloaded
;
; A64-LABEL: from_static_two_fields:
; A64: g_cjHeapRangeStart
; A64: g_cjHeapRangeEnd
; A64: lsr {{x[0-9]+}}, {{x[0-9]+}}, #16
; A64: __cj_heap_range_scan_slow
; A64: CJ_MCC_LoadBarrierOnOopFieldPreloaded
define ptr addrspace(1) @from_static_two_fields() gc "cangjie" {
  %obj = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  %s1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %v1 = load ptr addrspace(1), ptr addrspace(1) %s1, align 8
  %s2 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  %v2 = load ptr addrspace(1), ptr addrspace(1) %s2, align 8
  call void @use_ptr(ptr addrspace(1) %v1)
  ret ptr addrspace(1) %v2
}

; 2. Chained read from a freshly allocated ZGC heap object:
;    Outer load has !cj.heap.slot, but the loaded pointer %child may point to
;    native storage (e.g. a string literal backing array). %child MUST be
;    shielded so %child+8 still checks g_cjHeapRangeStart/End at runtime, yet
;    uses the inline 3-instruction ZGC load fast path on the hot heap arm.
; IR-LABEL: define ptr addrspace(1) @from_heap_alloc_chained()
; IR: %[[CHILD:.*]] = load ptr addrspace(1), ptr addrspace(1) {{.*}}, !cj.heap.slot
; IR-NEXT: %[[CHK:.*]] = call ptr addrspace(1) @llvm.strip.invariant.group.p1(ptr addrspace(1) %[[CHILD]])
; IR: %[[INNER:.*]] = getelementptr inbounds{{( nuw)?}} i8, ptr addrspace(1) %[[CHK]], i64 8
; IR: load ptr addrspace(1), ptr addrspace(1) %[[INNER]]
; IR-NOT: !cj.heap.slot
;
; X64-LABEL: from_heap_alloc_chained:
; X64: g_cjHeapRangeStart
; X64: g_cjHeapRangeEnd
; X64: __cj_heap_range_scan_slow
; X64: CJ_MCC_LoadBarrierOnOopFieldPreloaded
;
; A64-LABEL: from_heap_alloc_chained:
; A64: g_cjHeapRangeStart
; A64: g_cjHeapRangeEnd
; A64: __cj_heap_range_scan_slow
; A64: CJ_MCC_LoadBarrierOnOopFieldPreloaded
define ptr addrspace(1) @from_heap_alloc_chained() gc "cangjie" {
  %owner = call ptr addrspace(1) @CJ_MCC_NewObject(ptr @ti, i32 32)
  call void @use_ptr(ptr addrspace(1) %owner)
  %slot = getelementptr inbounds i8, ptr addrspace(1) %owner, i64 8
  %child = load ptr addrspace(1), ptr addrspace(1) %slot, align 8
  %inner = getelementptr inbounds i8, ptr addrspace(1) %child, i64 8
  %v = load ptr addrspace(1), ptr addrspace(1) %inner, align 8
  ret ptr addrspace(1) %v
}

; 3. Mixed PHI combining a static global struct and a loaded reference:
;    Shielding the read producer preserves the global arm in the PHI.
; IR-LABEL: define ptr addrspace(1) @mixed_global_phi(
; IR: %[[LD:.*]] = load ptr addrspace(1), ptr addrspace(1) %base
; IR-NEXT: %[[CHK:.*]] = call ptr addrspace(1) @llvm.strip.invariant.group.p1(ptr addrspace(1) %[[LD]])
; IR: select i1 %cond, ptr addrspace(1) addrspacecast (ptr @gstruct to ptr addrspace(1)), ptr addrspace(1) %[[CHK]]
define ptr addrspace(1) @mixed_global_phi(ptr addrspace(1) %base, i1 %cond) gc "cangjie" {
  %obj = load ptr addrspace(1), ptr addrspace(1) %base, align 8
  %g = addrspacecast ptr @gstruct to ptr addrspace(1)
  %sel = select i1 %cond, ptr addrspace(1) %g, ptr addrspace(1) %obj
  %v = load ptr addrspace(1), ptr addrspace(1) %sel, align 8
  ret ptr addrspace(1) %v
}

; 4. Atomic load reached through a loaded reference must also shield the read.
; IR-LABEL: define ptr addrspace(1) @atomic_from_read(
; IR: %[[LD:.*]] = load ptr addrspace(1), ptr addrspace(1) %base
; IR-NEXT: %[[CHK:.*]] = call ptr addrspace(1) @llvm.strip.invariant.group.p1(ptr addrspace(1) %[[LD]])
; IR: @llvm.cj.atomic.load(ptr addrspace(1) %[[CHK]],
define ptr addrspace(1) @atomic_from_read(ptr addrspace(1) %base) gc "cangjie" {
  %obj = load ptr addrspace(1), ptr addrspace(1) %base, align 8
  %slot = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  %v = call ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 2)
  ret ptr addrspace(1) %v
}
