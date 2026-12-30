; RUN: opt -passes=cj-partial-escape-analysis -S %s | FileCheck %s
; RUN: opt -passes='cj-partial-escape-analysis,function(loop-mssa(licm)),cj-rewrite-statepoint,verify' -S %s | FileCheck %s --check-prefix=LICM

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.Pair = type { i64, i64 }
%ObjLayout.Triple = type { i64, i64, i64 }
%ObjLayout.RefPair = type { i64, ptr addrspace(1) }
%ArrayBase = type { i64 }
%ArrayLayout.Obj = type { %ArrayBase, [0 x ptr addrspace(1)] }
%String = type { ptr addrspace(1), i32, i32 }

@Pair.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@Pair.ti = global %TypeInfo { ptr null, i8 -128, i8 -64, i16 2, i32 16, ptr null, i32 0, i8 8, i8 0, i16 0, ptr @Pair.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

@Triple.ti.offsets = private constant [3 x i32] [i32 0, i32 8, i32 16]
@Triple.ti = global %TypeInfo { ptr null, i8 -128, i8 -64, i16 3, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr @Triple.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !1

@RefPair.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @Pair.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !2
@ObjArr.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !3

@backing = external global ptr addrspace(1)

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr, i64)
declare void @llvm.cj.memset.p0(ptr writeonly, i8, i64, i1)
declare void @llvm.memset.p0.i64(ptr writeonly, i8, i64, i1)
declare void @llvm.memcpy.p0.p0.i64(ptr noalias writeonly, ptr noalias readonly, i64, i1)
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @may_gc() gc "cangjie"
declare void @use_string(ptr) gc "cangjie"
declare void @fill_string(ptr sret(%String)) gc "cangjie"
declare void @borrow_obj(ptr addrspace(1)) gc "cangjie"

; Positive 1: Stack-promoted non-ref object whose payload is fully overwritten
; skips the payload memset completely.
; CHECK-LABEL: define i64 @promoted_pair_full_init(
; CHECK:       alloca { ptr, %ObjLayout.Pair }
; CHECK-NOT:   @llvm.memset
; CHECK-NOT:   @llvm.cj.memset
; CHECK:       ret i64
define i64 @promoted_pair_full_init(i64 %a, i64 %b) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Pair.ti, i32 24)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %a, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  store i64 %b, ptr addrspace(1) %p1, align 8
  %v0 = load i64, ptr addrspace(1) %p0, align 8
  %v1 = load i64, ptr addrspace(1) %p1, align 8
  %sum = add i64 %v0, %v1
  ret i64 %sum
}

; Regression 2 (GC SAFETY): Stack-promoted ref-bearing object MUST preserve its
; payload cj.memset during early CGSCC PEA until post-safepoint CJGCLiveAnalysis.
; CHECK-LABEL: define ptr addrspace(1) @promoted_refpair_full_init(
; CHECK:       alloca { ptr, %ObjLayout.RefPair }
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       ret ptr addrspace(1)
define ptr addrspace(1) @promoted_refpair_full_init(i64 %a, ptr addrspace(1) %r) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @RefPair.ti, i32 24)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %a, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %r, ptr addrspace(1) %obj, ptr addrspace(1) %p1)
  call void @may_gc()
  %res = load ptr addrspace(1), ptr addrspace(1) %p1, align 8
  ret ptr addrspace(1) %res
}

; Positive 3: Partially initialized stack-promoted non-ref object (fields 0 and
; 1 written, field 2 untouched before read) emits selective inline 8-byte zero
; store for ONLY field 2 instead of a 24-byte payload memset.
; CHECK-LABEL: define i64 @promoted_triple_selective_zero(
; CHECK:       alloca { ptr, %ObjLayout.Triple }
; CHECK-NOT:   @llvm.memset
; CHECK:       getelementptr inbounds i8, ptr %{{.*}}, i64 24
; CHECK:       store i64 0, ptr %{{.*}}, align 8
; CHECK:       ret i64
define i64 @promoted_triple_selective_zero(i64 %a, i64 %b) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Triple.ti, i32 32)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %a, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  store i64 %b, ptr addrspace(1) %p1, align 8
  %p2 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 24
  %v2 = load i64, ptr addrspace(1) %p2, align 8
  ret i64 %v2
}

; Regression 4 (GC SAFETY): Ref-bearing stack %String struct initialized with
; cj.memset before a safepoint-capable gcread.static.ref MUST preserve cj.memset
; during early CGSCC PEA so ZGC stack root scanning never reads uninitialized
; stack slots.
; CHECK-LABEL: define void @dead_stack_string_cj_memset(
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       call ptr addrspace(1) @llvm.cj.gcread.static.ref
; CHECK:       call void @use_string(ptr %s)
define void @dead_stack_string_cj_memset() gc "cangjie" {
entry:
  %s = alloca %String, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
  %p = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @backing)
  store ptr addrspace(1) %p, ptr %s, align 8
  %f1 = getelementptr inbounds i8, ptr %s, i64 8
  store i32 3, ptr %f1, align 8
  %f2 = getelementptr inbounds i8, ptr %s, i64 12
  store i32 5, ptr %f2, align 4
  call void @use_string(ptr %s)
  ret void
}

; Positive 5: Entry-block cj.memset on non-ref stack %ObjLayout.Pair whose only
; uses are in a dominated cold block that immediately overwrites all 16 bytes
; before any call.
; CHECK-LABEL: define void @dead_entry_cj_memset_cold_overwrite(
; CHECK-NOT:   @llvm.cj.memset
; CHECK:       cold:
; CHECK:       call void @use_string(ptr %p)
define void @dead_entry_cj_memset_cold_overwrite(i1 %cond) gc "cangjie" {
entry:
  %p = alloca %ObjLayout.Pair, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %p, i8 0, i64 16, i1 false)
  br i1 %cond, label %cold, label %exit

cold:
  store i64 10, ptr %p, align 8
  %f1 = getelementptr inbounds i8, ptr %p, i64 8
  store i64 20, ptr %f1, align 8
  call void @use_string(ptr %p)
  br label %exit

exit:
  ret void
}

; Regression 6 (GC SAFETY): Ref-bearing sret(%String) buffer MUST preserve its
; zero-initialization memset during early CGSCC PEA until post-safepoint
; CJGCLiveAnalysis.
; CHECK-LABEL: define void @dead_sret_memset(
; CHECK:       call void @llvm.memset.p0.i64(
; CHECK:       store ptr addrspace(1) %p, ptr %out
; CHECK:       ret void
define void @dead_sret_memset(ptr sret(%String) align 8 %out, ptr addrspace(1) %p) gc "cangjie" {
entry:
  call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 16, i1 false)
  store ptr addrspace(1) %p, ptr %out, align 8
  %f1 = getelementptr inbounds i8, ptr %out, i64 8
  store i32 1, ptr %f1, align 8
  %f2 = getelementptr inbounds i8, ptr %out, i64 12
  store i32 2, ptr %f2, align 4
  ret void
}

; Positive 6b: Dead llvm.memset on non-ref sret(%ObjLayout.Pair) buffer
; immediately overwritten before return IS eliminated.
; CHECK-LABEL: define void @dead_nonref_sret_memset(
; CHECK-NOT:   @llvm.memset
; CHECK:       store i64 %a, ptr %out
; CHECK:       ret void
define void @dead_nonref_sret_memset(ptr sret(%ObjLayout.Pair) align 8 %out, i64 %a, i64 %b) gc "cangjie" {
entry:
  call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 16, i1 false)
  store i64 %a, ptr %out, align 8
  %f1 = getelementptr inbounds i8, ptr %out, i64 8
  store i64 %b, ptr %f1, align 8
  ret void
}

; Negative 1 (GC SAFETY): Safepoint call @may_gc occurs BETWEEN partial field
; init (ref field 0 written) and remaining field init — cj.memset (or shrunk
; zeroing of remaining fields) MUST NOT drop zeroing of uninitialized ref slots!
; Here %rp = { i64, ptr addrspace(1) }: field 0 (i64) is written before @may_gc,
; while ref field 1 is only written AFTER @may_gc -> cj.memset covering ref
; field 1 MUST be preserved before @may_gc!
; CHECK-LABEL: define void @neg_safepoint_before_ref_field_init(
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       call void @may_gc()
define void @neg_safepoint_before_ref_field_init(i64 %v, ptr addrspace(1) %p) gc "cangjie" {
entry:
  %rp = alloca %ObjLayout.RefPair, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %rp, i8 0, i64 16, i1 false)
  store i64 %v, ptr %rp, align 8
  call void @may_gc()
  %f1 = getelementptr inbounds i8, ptr %rp, i64 8
  store ptr addrspace(1) %p, ptr %f1, align 8
  call void @use_string(ptr %rp)
  ret void
}

; Negative 1b (GC SAFETY): Safepoint call @may_gc occurs before ANY field init
; of %s, and %s is ONLY partially initialized after @may_gc (ref slot NOT written)
; -> cj.memset MUST be preserved!
; CHECK-LABEL: define void @neg_safepoint_before_partial_init(
; CHECK:       call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
; CHECK:       call void @may_gc()
define void @neg_safepoint_before_partial_init() gc "cangjie" {
entry:
  %s = alloca %String, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
  call void @may_gc()
  %f1 = getelementptr inbounds i8, ptr %s, i64 8
  store i32 1, ptr %f1, align 8
  %f2 = getelementptr inbounds i8, ptr %s, i64 12
  store i32 2, ptr %f2, align 4
  call void @use_string(ptr %s)
  ret void
}

; Negative 2 (GC SAFETY): Alloca passed as sret to a safepoint-capable callee
; without prior initialization — cj.memset MUST be preserved!
; CHECK-LABEL: define void @neg_sret_call_preserves_cj_memset(
; CHECK:       call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
; CHECK:       call void @fill_string(ptr sret(%String) %s)
define void @neg_sret_call_preserves_cj_memset() gc "cangjie" {
entry:
  %s = alloca %String, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
  call void @fill_string(ptr sret(%String) %s)
  call void @use_string(ptr %s)
  ret void
}

; Negative 3 (GC SAFETY): Stack-promoted ref-bearing object where a safepoint
; happens BEFORE its ref field is written — cj.memset MUST be preserved!
; CHECK-LABEL: define ptr addrspace(1) @neg_promoted_refpair_safepoint_before_init(
; CHECK:       alloca { ptr, %ObjLayout.RefPair }
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       call void @may_gc()
define ptr addrspace(1) @neg_promoted_refpair_safepoint_before_init(i64 %a, ptr addrspace(1) %r) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @RefPair.ti, i32 24)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %a, ptr addrspace(1) %p0, align 8
  call void @may_gc()
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %r, ptr addrspace(1) %obj, ptr addrspace(1) %p1)
  %res = load ptr addrspace(1), ptr addrspace(1) %p1, align 8
  ret ptr addrspace(1) %res
}

; Negative 4 (LOOP HOISTED NEWOBJECT): A stack-promoted object inside a loop
; whose second field is NOT reinitialized at the allocation point (e.g., because
; eliminateRedundantHeapZeroing dropped its initial zero store) MUST re-zero
; that uncovered field inside the loop body on every iteration so mutated values
; from iteration k do not leak into iteration k+1.
; CHECK-LABEL: define i64 @neg_hoisted_newobject_rezero_in_loop(
; CHECK:       alloca { ptr, %ObjLayout.Pair }
; CHECK:       loop:
; CHECK:       store i64 0, ptr %{{.*}}, align 16
; CHECK:       add i64
define i64 @neg_hoisted_newobject_rezero_in_loop(i64 %n) gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %acc = phi i64 [ 0, %entry ], [ %acc2, %loop ]
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Pair.ti, i32 24)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %i, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  %cur = load i64, ptr addrspace(1) %p1, align 8
  %inc = add i64 %cur, 1
  store i64 %inc, ptr addrspace(1) %p1, align 8
  %v1 = load i64, ptr addrspace(1) %p1, align 8
  %acc2 = add i64 %acc, %v1
  %next = add i64 %i, 1
  %cmp = icmp slt i64 %next, %n
  br i1 %cmp, label %loop, label %exit

exit:
  ret i64 %acc2
}

; Negative 5 (LOOP HOISTED REF OBJECT WITH CONDITIONAL WRITE / SAFEPOINT):
; A loop-hoisted ref-bearing object whose ref slot is only written conditionally
; (or after a safepoint) MUST re-clear the ref slot via cj.memset inside the
; loop body on every iteration so stale iteration-(k-1) refs cannot survive.
; CHECK-LABEL: define ptr addrspace(1) @neg_hoisted_refpair_cond_rezero(
; CHECK:       alloca { ptr, %ObjLayout.RefPair }
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       loop:
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       call void @may_gc()
define ptr addrspace(1) @neg_hoisted_refpair_cond_rezero(i64 %n, i1 %cond, ptr addrspace(1) %r) gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @RefPair.ti, i32 24)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  store i64 %i, ptr addrspace(1) %p0, align 8
  call void @may_gc()
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 16
  br i1 %cond, label %write_ref, label %cont

write_ref:
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %r, ptr addrspace(1) %obj, ptr addrspace(1) %p1)
  br label %cont

cont:
  %res = load ptr addrspace(1), ptr addrspace(1) %p1, align 8
  %next = add i64 %i, 1
  %cmp = icmp slt i64 %next, %n
  br i1 %cmp, label %loop, label %exit

exit:
  ret ptr addrspace(1) %res
}

; Negative 6 (LOOP HOISTED NEWOBJARRAY): A loop-hoisted CJ_MCC_NewObjArray whose
; elements are not fully overwritten before a safepoint/read MUST re-clear its
; elements via cj.memset inside the loop body on every iteration.
; CHECK-LABEL: define ptr addrspace(1) @neg_hoisted_newobjarray_rezero(
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       loop:
; CHECK:       call void @llvm.cj.memset.p0(
; CHECK:       call void @may_gc()
define ptr addrspace(1) @neg_hoisted_newobjarray_rezero(i64 %n, i1 %cond, ptr addrspace(1) %r) gc "cangjie" {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %arr = call noalias ptr addrspace(1) @CJ_MCC_NewObjArray(ptr @ObjArr.ti, i64 2)
  %e0 = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %r, ptr addrspace(1) %arr, ptr addrspace(1) %e0)
  call void @may_gc()
  %e1 = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 24
  br i1 %cond, label %write_e1, label %cont

write_e1:
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %r, ptr addrspace(1) %arr, ptr addrspace(1) %e1)
  br label %cont

cont:
  %res = load ptr addrspace(1), ptr addrspace(1) %e1, align 8
  %next = add i64 %i, 1
  %cmp = icmp slt i64 %next, %n
  br i1 %cmp, label %loop, label %exit

exit:
  ret ptr addrspace(1) %res
}

; Negative 7 (UNREACHABLE BLOCK DT SAFETY): An alloca with a leaf user in an
; unreachable basic block must not crash DominatorTree::findNearestCommonDominator
; inside isEntryMemsetOverwrittenAtFirstUse.
; CHECK-LABEL: define void @neg_unreachable_use_no_crash(
; CHECK:       call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
define void @neg_unreachable_use_no_crash() gc "cangjie" {
entry:
  %s = alloca %String, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
  call void @may_gc()
  ret void

dead_bb:
  call void @use_string(ptr %s)
  ret void
}

; Negative 8 (GC SAFETY / LICM PREHEADER LOAD): Entry-block cj.memset on a
; ref-bearing %String alloca whose uses live inside a conditional block in a
; loop MUST be preserved! Otherwise post-CGSCC LICM hoists
; `%s.promoted = load ptr addrspace(1), ptr %s` into loop.preheader (reading
; uninitialized stack bytes) and CJGCLiveAnalysis marks uninitialized %s in
; "struct-live" at @may_gc() before the loop.
; CHECK-LABEL: define void @neg_entry_cj_memset_ref_alloca_in_loop(
; CHECK:       %s = alloca %String, align 8
; CHECK:       call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
; CHECK:       call void @may_gc()
; LICM-LABEL:  define void @neg_entry_cj_memset_ref_alloca_in_loop(
; LICM:        %s = alloca %String, align 8
; LICM:        call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
; LICM:        @llvm.cj.gc.statepoint({{.*}}@may_gc
declare i1 @check_loop_cond(i64) nounwind

define void @neg_entry_cj_memset_ref_alloca_in_loop(i64 %n, ptr addrspace(1) %arr) gc "cangjie" {
entry:
  %s = alloca %String, align 8
  call void @llvm.cj.memset.p0(ptr align 8 %s, i8 0, i64 16, i1 false)
  call void @may_gc()
  %cmp0 = icmp sgt i64 %n, 0
  br i1 %cmp0, label %loop, label %exit

loop:
  %i = phi i64 [ 0, %entry ], [ %next, %latch ]
  %c = call i1 @check_loop_cond(i64 %i)
  br i1 %c, label %use_s, label %latch

use_s:
  %p = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @backing)
  store ptr addrspace(1) %p, ptr %s, align 8
  %f1 = getelementptr inbounds i8, ptr %s, i64 8
  store i32 0, ptr %f1, align 8
  %f2 = getelementptr inbounds i8, ptr %s, i64 12
  store i32 5, ptr %f2, align 4
  %lp = load ptr addrspace(1), ptr %s, align 8
  %dst0 = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 16
  store ptr addrspace(1) %lp, ptr addrspace(1) %dst0, align 8
  %l64 = load i64, ptr %f1, align 8
  %dst1 = getelementptr inbounds i8, ptr addrspace(1) %arr, i64 24
  store i64 %l64, ptr addrspace(1) %dst1, align 8
  br label %latch

latch:
  %next = add i64 %i, 1
  %cont = icmp slt i64 %next, %n
  br i1 %cont, label %loop, label %after

after:
  call void @may_gc()
  br label %exit

exit:
  ret void
}

; Negative 9 (aliasing read on captured stack alloca): An alloca whose address
; was previously stored in memory can be read via a LoadInst pointer in memcpy
; between memset and overwriting stores; memset MUST NOT be eliminated.
; CHECK-LABEL: define void @neg_dead_stack_memset_aliasing_load_memcpy(
; CHECK:       call void @llvm.memset.p0.i64(ptr align 8 %a, i8 0, i64 16, i1 false)
; CHECK:       call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %alias, i64 16, i1 false)
define void @neg_dead_stack_memset_aliasing_load_memcpy(ptr %slot, ptr %dst, i64 %x, i64 %y) gc "cangjie" {
entry:
  %a = alloca %ObjLayout.Pair, align 8
  store ptr %a, ptr %slot, align 8
  %alias = load ptr, ptr %slot, align 8
  call void @llvm.memset.p0.i64(ptr align 8 %a, i8 0, i64 16, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %alias, i64 16, i1 false)
  store i64 %x, ptr %a, align 8
  %f1 = getelementptr inbounds i8, ptr %a, i64 8
  store i64 %y, ptr %f1, align 8
  call void @use_string(ptr %a)
  ret void
}

; Negative 10 (aliasing read on non-noalias sret argument): Another Argument
; may alias a non-noalias sret buffer; memcpy from %other between memset and
; overwriting stores MUST preserve the memset.
; CHECK-LABEL: define void @neg_dead_sret_memset_aliasing_arg_memcpy(
; CHECK:       call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 16, i1 false)
; CHECK:       call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %other, i64 16, i1 false)
define void @neg_dead_sret_memset_aliasing_arg_memcpy(ptr sret(%ObjLayout.Pair) align 8 %out, ptr %other, ptr %dst, i64 %x, i64 %y) gc "cangjie" {
entry:
  call void @llvm.memset.p0.i64(ptr align 8 %out, i8 0, i64 16, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %dst, ptr %other, i64 16, i1 false)
  store i64 %x, ptr %out, align 8
  %f1 = getelementptr inbounds i8, ptr %out, i64 8
  store i64 %y, ptr %f1, align 8
  ret void
}

!0 = !{%ObjLayout.Pair undef}
!1 = !{%ObjLayout.Triple undef}
!2 = !{%ObjLayout.RefPair undef}
!3 = !{%ArrayLayout.Obj undef}
