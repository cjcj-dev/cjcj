; RUN: opt -passes='function(cj-generic-intrinsic-opt)' -S < %s | FileCheck %s
; RUN: opt -passes='function(cj-generic-intrinsic-opt,sroa,early-cse,instcombine)' -S < %s | FileCheck %s --check-prefix=FOLD

; Wasm32 objects have an 8-byte header behind a 4-byte TypeInfo pointer
; (CJW_OBJECT_HEADER_SIZE). The generic copies must address the payload @8 like
; codegen and the runtime do, not the zero header word @4.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Pair = type { i64, i32 }

@Bool.ti = external global %TypeInfo, !RelatedType !0
@IntNative.ti = external global %TypeInfo, !RelatedType !0
@UIntNative.ti = external global %TypeInfo, !RelatedType !0
@CString.ti = external global %TypeInfo, !RelatedType !0
@Int64.ti = external global %TypeInfo, !RelatedType !0
@Pair.ti = external global %TypeInfo, !RelatedType !1

declare void @llvm.cj.assign.generic(ptr addrspace(1), ptr addrspace(1), ptr)
declare void @llvm.cj.gcread.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.cj.gcwrite.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare zeroext i1 @predicate()

; CHECK-LABEL: define void @assign_bool(
; CHECK-NEXT:    [[DST:%.*]] = getelementptr i8, ptr addrspace(1) %dst, i32 8
; CHECK-NEXT:    [[SRC:%.*]] = getelementptr i8, ptr addrspace(1) %src, i32 8
; CHECK-NEXT:    call void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) align 8 [[DST]], ptr addrspace(1) align 8 [[SRC]], i64 1, i1 false)
; CHECK-NEXT:    ret void
define void @assign_bool(ptr addrspace(1) %dst, ptr addrspace(1) %src) gc "cangjie" {
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @Bool.ti)
  ret void
}

; Iterator.filter: the predicate result is boxed, generically assigned to
; another box and unboxed. Copying the header word instead folds it to false.
; CHECK-LABEL: define void @filter_predicate(
; CHECK:         getelementptr i8, ptr addrspace(1) %dst, i32 8
; CHECK-NEXT:    getelementptr i8, ptr addrspace(1) %src, i32 8
; CHECK-NEXT:    call void @llvm.memcpy
; FOLD-LABEL: define void @filter_predicate(
; FOLD:         [[CALL:%.*]] = call zeroext i1 @predicate()
; FOLD-NEXT:    [[ENUM:%.*]] = zext i1 [[CALL]] to i8
; FOLD-NEXT:    store i8 [[ENUM]], ptr %out, align 1
; FOLD-NEXT:    ret void
define void @filter_predicate(ptr %out) gc "cangjie" {
  %src.box = alloca { ptr, i32, i64 }, align 8
  %dst.box = alloca { ptr, i32, i64 }, align 8
  store { ptr, i32, i64 } { ptr @Bool.ti, i32 0, i64 0 }, ptr %src.box, align 8
  store { ptr, i32, i64 } { ptr @Bool.ti, i32 0, i64 0 }, ptr %dst.box, align 8
  %src = addrspacecast ptr %src.box to ptr addrspace(1)
  %dst = addrspacecast ptr %dst.box to ptr addrspace(1)
  %call = call zeroext i1 @predicate()
  %enum = zext i1 %call to i8
  %src.payload = getelementptr ptr, ptr addrspace(1) %src, i32 2
  store i8 %enum, ptr addrspace(1) %src.payload, align 1
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @Bool.ti)
  %dst.payload = getelementptr ptr, ptr addrspace(1) %dst, i32 2
  %value = load i8, ptr addrspace(1) %dst.payload, align 1
  store i8 %value, ptr %out, align 1
  ret void
}

; CHECK-LABEL: define void @assign_struct(
; CHECK-NEXT:    [[DST:%.*]] = getelementptr i8, ptr addrspace(1) %dst, i32 8
; CHECK-NEXT:    [[SRC:%.*]] = getelementptr i8, ptr addrspace(1) %src, i32 8
; CHECK-NEXT:    call void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) align 8 [[DST]], ptr addrspace(1) align 8 [[SRC]], i64 16, i1 false)
define void @assign_struct(ptr addrspace(1) %dst, ptr addrspace(1) %src) gc "cangjie" {
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @Pair.ti)
  ret void
}

; Between two stack boxes the size comes from the TypeInfo at run time.
; CHECK-LABEL: define void @assign_dynamic(
; CHECK:         [[SIZEPTR:%.*]] = getelementptr %{{.*}}, ptr %ti, i32 0, i32 4
; CHECK-NEXT:    [[SIZE:%.*]] = load i32, ptr [[SIZEPTR]], align 4
; CHECK-NEXT:    [[DST:%.*]] = getelementptr i8, ptr addrspace(1) %dst, i32 8
; CHECK-NEXT:    [[SRC:%.*]] = getelementptr i8, ptr addrspace(1) %src, i32 8
; CHECK-NEXT:    call void @llvm.memcpy.p1.p1.i32(ptr addrspace(1) align 8 [[DST]], ptr addrspace(1) align 8 [[SRC]], i32 [[SIZE]], i1 false)
define void @assign_dynamic(ptr %ti) gc "cangjie" {
  %src.box = alloca [24 x i8], align 8
  %dst.box = alloca [24 x i8], align 8
  %src = addrspacecast ptr %src.box to ptr addrspace(1)
  %dst = addrspacecast ptr %dst.box to ptr addrspace(1)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @read_box(
; CHECK:         [[DST:%.*]] = getelementptr i8, ptr addrspace(1) %dst, i32 8
; CHECK-NEXT:    call void @llvm.memcpy.p1.p1.i32(ptr addrspace(1) align 8 [[DST]], ptr addrspace(1) align 8 %field, i32 %size, i1 false)
define void @read_box(i32 %size) gc "cangjie" {
  %obj.box = alloca [32 x i8], align 8
  %dst.box = alloca [24 x i8], align 8
  %obj = addrspacecast ptr %obj.box to ptr addrspace(1)
  %dst = addrspacecast ptr %dst.box to ptr addrspace(1)
  %field = getelementptr i8, ptr addrspace(1) %obj, i32 16
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %dst, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 %size)
  ret void
}

; CHECK-LABEL: define void @write_box(
; CHECK:         [[SRC:%.*]] = getelementptr i8, ptr addrspace(1) %src, i32 8
; CHECK-NEXT:    call void @llvm.memcpy.p1.p1.i32(ptr addrspace(1) align 8 %field, ptr addrspace(1) align 8 [[SRC]], i32 %size, i1 false)
define void @write_box(i32 %size) gc "cangjie" {
  %obj.box = alloca [32 x i8], align 8
  %src.box = alloca [24 x i8], align 8
  %obj = addrspacecast ptr %obj.box to ptr addrspace(1)
  %src = addrspacecast ptr %src.box to ptr addrspace(1)
  %field = getelementptr i8, ptr addrspace(1) %obj, i32 16
  call void @llvm.cj.gcwrite.generic(ptr addrspace(1) %obj, ptr addrspace(1) %field, ptr addrspace(1) %src, i32 %size)
  ret void
}

; Pointer-width primitives take 4 bytes on Wasm32; an 8-byte copy would run
; past the payload. Int64 keeps its 8 bytes.
; CHECK-LABEL: define void @assign_native_width(
; CHECK:         call void @llvm.memcpy.p1.p1.i64({{.*}}, i64 4, i1 false)
; CHECK:         call void @llvm.memcpy.p1.p1.i64({{.*}}, i64 4, i1 false)
; CHECK:         call void @llvm.memcpy.p1.p1.i64({{.*}}, i64 4, i1 false)
; CHECK:         call void @llvm.memcpy.p1.p1.i64({{.*}}, i64 8, i1 false)
; CHECK-NEXT:    ret void
define void @assign_native_width(ptr addrspace(1) %dst, ptr addrspace(1) %src) gc "cangjie" {
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @IntNative.ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @UIntNative.ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @CString.ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %dst, ptr addrspace(1) %src, ptr @Int64.ti)
  ret void
}

!0 = !{i64 undef}
!1 = !{%Pair undef}
