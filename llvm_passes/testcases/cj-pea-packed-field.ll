; RUN: opt -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.Packed = type <{ i8, ptr addrspace(1), [7 x i8] }>
@Packed.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 3, i32 16, ptr null, i32 0, i8 1, i8 0, i16 -32766, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1), ptr addrspace(1), ptr, i64)

; The promoted object is aligned, but the field starts one byte past its header.
; CHECK-LABEL: @promoted_field(
; CHECK: alloca { ptr, %ObjLayout.Packed }
; CHECK: @llvm.memcpy.p1.p0.i64(ptr addrspace(1) align 1 %field, ptr align 1 %src, i64 8
; CHECK: store ptr addrspace(1) %ref, ptr %{{.*}}, align 1{{$}}
define void @promoted_field(ptr addrspace(1) %ref, ptr %src) gc "cangjie" {
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Packed.ti, i32 24)
  %field = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 9
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %obj, ptr addrspace(1) %field, ptr %src, i64 8)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %ref, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 1)
  ret void
}

!0 = !{%ObjLayout.Packed undef}
