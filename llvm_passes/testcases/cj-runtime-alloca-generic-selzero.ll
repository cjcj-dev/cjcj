; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Pair = type { i64, i64 }
%RefPair = type { ptr addrspace(1), i64 }

@Pair.ti = external global %TypeInfo, !RelatedType !0 #0
@RefPair.ti = external global %TypeInfo, !RelatedType !1 #0

declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare void @llvm.cj.gcread.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.memset.p1.i64(ptr addrspace(1) writeonly, i8, i64, i1)
declare void @may_gc() gc "cangjie"
declare void @consume(ptr addrspace(1) noalias sret(i8), ptr) gc "cangjie"

; Positive 1: Stack-promoted alloca.generic whose non-ref payload is immediately
; overwritten by stores omits the redundant payload memset.
; CHECK-LABEL: define void @alloca_generic_full_store_omits_memset(
; CHECK:       alloca { ptr, %Pair }
; CHECK-NOT:   @llvm.memset
; CHECK:       ret void
define void @alloca_generic_full_store_omits_memset(i64 %a, i64 %b) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Pair.ti, i32 16)
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %box, i64 8
  store i64 %a, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %box, i64 16
  store i64 %b, ptr addrspace(1) %p1, align 8
  call void @consume(ptr addrspace(1) noalias sret(i8) %box, ptr @Pair.ti)
  ret void
}

; Positive 2: Stack-promoted alloca.generic (non-ref) immediately filled by
; cj.gcread.generic of exact payload size omits the redundant payload memset.
; CHECK-LABEL: define void @alloca_generic_gcread_nonref_omits_memset(
; CHECK:       alloca { ptr, %Pair }
; CHECK-NOT:   @llvm.memset
; CHECK:       call void @llvm.cj.gcread.generic
define void @alloca_generic_gcread_nonref_omits_memset(ptr addrspace(1) %base, ptr addrspace(1) %src) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Pair.ti, i32 16)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %box, ptr addrspace(1) %base, ptr addrspace(1) %src, i32 16)
  call void @consume(ptr addrspace(1) noalias sret(i8) %box, ptr @Pair.ti)
  ret void
}

; Positive 3: Immediate redundant zero memset on freshly lowered malloc.object
; payload is eliminated directly during runtime lowering.
; CHECK-LABEL: define ptr addrspace(1) @malloc_object_immediate_zero_memset(
; CHECK:       call noalias ptr addrspace(1) @CJ_MCC_NewObject
; CHECK-NOT:   @llvm.memset
; CHECK:       ret ptr addrspace(1) %obj
define ptr addrspace(1) @malloc_object_immediate_zero_memset() gc "cangjie" {
entry:
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @Pair.ti, i32 16)
  %payload = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.memset.p1.i64(ptr addrspace(1) %payload, i8 0, i64 16, i1 false)
  ret ptr addrspace(1) %obj
}

; Negative 1 (GC SAFETY): Ref-bearing alloca.generic with a safepoint call
; before field initialization MUST preserve its payload memset.
; CHECK-LABEL: define void @neg_alloca_generic_ref_safepoint_keeps_memset(
; CHECK:       alloca { ptr, %RefPair }
; CHECK:       call void @llvm.memset.p0.i64(ptr align 8 %{{.*}}, i8 0, i64 16, i1 false)
; CHECK:       call void @may_gc()
define void @neg_alloca_generic_ref_safepoint_keeps_memset(ptr addrspace(1) %r, i64 %v) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @RefPair.ti, i32 16)
  call void @may_gc()
  %p0 = getelementptr inbounds i8, ptr addrspace(1) %box, i64 8
  store ptr addrspace(1) %r, ptr addrspace(1) %p0, align 8
  %p1 = getelementptr inbounds i8, ptr addrspace(1) %box, i64 16
  store i64 %v, ptr addrspace(1) %p1, align 8
  call void @consume(ptr addrspace(1) noalias sret(i8) %box, ptr @RefPair.ti)
  ret void
}

; Negative 2 (GC SAFETY): Ref-bearing alloca.generic filled by cj.gcread.generic
; MUST preserve its payload memset (CJGCLiveAnalysis does not model
; cj.gcread.generic as a GC field def).
; CHECK-LABEL: define void @neg_alloca_generic_ref_gcread_keeps_memset(
; CHECK:       alloca { ptr, %RefPair }
; CHECK:       call void @llvm.memset.p0.i64(ptr align 8 %{{.*}}, i8 0, i64 16, i1 false)
define void @neg_alloca_generic_ref_gcread_keeps_memset(ptr addrspace(1) %base, ptr addrspace(1) %src) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @RefPair.ti, i32 16)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %box, ptr addrspace(1) %base, ptr addrspace(1) %src, i32 16)
  call void @consume(ptr addrspace(1) noalias sret(i8) %box, ptr @RefPair.ti)
  ret void
}

attributes #0 = { "CFileKlass" "NotModifiableClass" }

!0 = !{%Pair undef}
!1 = !{%RefPair undef}
