; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s

; A stack box has the heap object layout: the TypeInfo pointer, a zero header
; word and the payload @8 (CJW_OBJECT_HEADER_SIZE), in an 8-byte aligned slot.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Pair = type { i32, i32 }

@Int64.ti = external global %TypeInfo, !RelatedType !0 #0
@Pair.ti = external global %TypeInfo, !RelatedType !1 #0

declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare void @fill(ptr addrspace(1) noalias sret(i8), ptr) gc "cangjie"

; CHECK-LABEL: define i64 @primitive_box(
; CHECK:         [[BOX:%.*]] = alloca { ptr, i32, i64 }, align 8
; CHECK:         store ptr @Int64.ti, ptr [[BOX]], align 4
; CHECK-NEXT:    [[WORD:%.*]] = getelementptr inbounds nuw { ptr, i32, i64 }, ptr [[BOX]], i32 0, i32 1
; CHECK-NEXT:    store i32 0, ptr [[WORD]], align 4
define i64 @primitive_box(i64 %x) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Int64.ti, i32 8)
  %payload = getelementptr ptr, ptr addrspace(1) %box, i32 2
  store i64 %x, ptr addrspace(1) %payload, align 8
  call void @fill(ptr addrspace(1) noalias sret(i8) %box, ptr @Int64.ti)
  ret i64 %x
}

; CHECK-LABEL: define i64 @struct_box(
; CHECK:         [[BOX:%.*]] = alloca { ptr, i32, %Pair }, align 8
; CHECK:         store ptr @Pair.ti, ptr [[BOX]], align 4
; CHECK-NEXT:    [[WORD:%.*]] = getelementptr inbounds nuw { ptr, i32, %Pair }, ptr [[BOX]], i32 0, i32 1
; CHECK-NEXT:    store i32 0, ptr [[WORD]], align 4
; CHECK-NEXT:    [[DATA:%.*]] = getelementptr i8, ptr [[BOX]], i32 8
; CHECK:         call void @llvm.memset.p0.i64(ptr align 8 [[DATA]], i8 0, i64 8, i1 false)
define i64 @struct_box(i64 %x) gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Pair.ti, i32 8)
  call void @fill(ptr addrspace(1) noalias sret(i8) %box, ptr @Pair.ti)
  ret i64 %x
}

attributes #0 = { "CFileKlass" "NotModifiableClass" }

!0 = !{i64 undef}
!1 = !{%Pair undef}
