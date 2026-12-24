; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s
; RUN: opt -passes='cj-runtime-lowering,function(sroa)' -S < %s | FileCheck %s --check-prefix=SROA

; A reference-free struct copy between distinct native objects becomes a memcpy
; before the optimizer runs, even when an object is not declared as the copied
; struct, so SROA can forward the copied fields.

%Block = type { [4 x i32] }
%Words = type { i64, i64 }
%Managed = type { i64, ptr addrspace(1) }

declare void @llvm.cj.copy.no.ref.struct.i64(ptr, ptr, i64)
declare void @use(ptr)

; CHECK-LABEL: define i32 @varray_to_struct(
; CHECK-NOT: call void @llvm.cj.copy.no.ref.struct
; CHECK: call void @llvm.memcpy.p0.p0.i64(ptr align 4 %block, ptr align 4 %array, i64 16, i1 false)
; CHECK-NOT: !AggType
; CHECK: ret i32
; SROA-LABEL: define i32 @varray_to_struct(
; SROA-NOT: load i32
; SROA: ret i32 %value
define i32 @varray_to_struct(i32 %value) gc "cangjie" {
  %array = alloca [4 x i32], align 4
  %block = alloca %Block, align 4
  %from = getelementptr [4 x i32], ptr %array, i64 0, i64 2
  store i32 %value, ptr %from, align 4
  call void @llvm.cj.copy.no.ref.struct.i64(ptr align 4 %block, ptr align 4 %array, i64 16), !AggType !0
  %to = getelementptr %Block, ptr %block, i64 0, i32 0, i64 2
  %result = load i32, ptr %to, align 4
  ret i32 %result
}

; The struct can also be a prefix of a larger object. No alignment is invented
; from the payload type when the call does not promise one.
; CHECK-LABEL: define void @larger_storage(
; CHECK: call void @llvm.memcpy.p0.p0.i64(ptr %words, ptr %bytes, i64 16, i1 false)
define void @larger_storage() gc "cangjie" {
  %bytes = alloca [24 x i8], align 1
  %words = alloca %Words, align 8
  call void @use(ptr %bytes)
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %words, ptr %bytes, i64 16), !AggType !1
  call void @use(ptr %words)
  ret void
}

; CHECK-LABEL: define void @compatible_sret(
; CHECK: call void @llvm.memcpy.p0.p0.i64(ptr align 4 %result, ptr align 4 %local, i64 16, i1 false)
define void @compatible_sret(ptr noalias sret([4 x i32]) %result) gc "cangjie" {
  %local = alloca %Block, align 4
  call void @use(ptr %local)
  call void @llvm.cj.copy.no.ref.struct.i64(ptr align 4 %result, ptr align 4 %local, i64 16), !AggType !0
  ret void
}

; The copy would run past the end of the source.
; CHECK-LABEL: define void @short_storage(
; CHECK: call void @llvm.cj.copy.no.ref.struct
define void @short_storage() gc "cangjie" {
  %short = alloca [3 x i32], align 4
  %block = alloca %Block, align 4
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %block, ptr %short, i64 16), !AggType !0
  ret void
}

; Storage with a managed slot keeps the typed copy.
; CHECK-LABEL: define void @managed_storage(
; CHECK: call void @llvm.cj.copy.no.ref.struct
define void @managed_storage() gc "cangjie" {
  %managed = alloca %Managed, align 8
  %words = alloca %Words, align 8
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %words, ptr %managed, i64 16), !AggType !1
  ret void
}

; memcpy requires disjoint ranges: one object, an interior pointer and unrelated
; arguments do not prove that.
; CHECK-LABEL: define void @same_object(
; CHECK: call void @llvm.cj.copy.no.ref.struct
define void @same_object() gc "cangjie" {
  %block = alloca %Block, align 4
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %block, ptr %block, i64 16), !AggType !0
  ret void
}

; CHECK-LABEL: define void @interior_pointer(
; CHECK: call void @llvm.cj.copy.no.ref.struct
define void @interior_pointer() gc "cangjie" {
  %array = alloca [8 x i32], align 4
  %block = alloca %Block, align 4
  %tail = getelementptr [8 x i32], ptr %array, i64 0, i64 4
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %block, ptr %tail, i64 16), !AggType !0
  ret void
}

; CHECK-LABEL: define void @unrelated_arguments(
; CHECK: call void @llvm.cj.copy.no.ref.struct
define void @unrelated_arguments(ptr %to, ptr %from) gc "cangjie" {
  call void @llvm.cj.copy.no.ref.struct.i64(ptr %to, ptr %from, i64 16), !AggType !0
  ret void
}

!0 = !{%Block undef}
!1 = !{%Words undef}
