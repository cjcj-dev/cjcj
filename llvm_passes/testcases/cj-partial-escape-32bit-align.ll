; RUN: opt -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s
; RUN: opt -mtriple=wasm32-unknown-wasi -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s

; 32-bit aggregates of references are 4-byte aligned. A copy to or from a field
; of a stack object must not promise the 8-byte alignment of 64-bit targets.

target datalayout = "e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64"
target triple = "thumbv7-unknown-linux-gnueabihf"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Slice = type { ptr addrspace(1), i32 }
%ObjLayout.Holder = type { i64, i32, %Slice }

@Holder.ti.offsets = private constant [3 x i32] [i32 0, i32 8, i32 12]
@Holder.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 3, i32 24, ptr inttoptr (i32 -2147483640 to ptr), i32 0, i8 8, i8 0, i16 -32765, ptr @Holder.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1), ptr addrspace(1), ptr, i32)
declare void @llvm.cj.gcread.struct.i32(ptr, ptr addrspace(1), ptr addrspace(1), i32)

; CHECK-LABEL: @field_copy(
; CHECK: alloca {{.*}}%ObjLayout.Holder }, align 8
; CHECK: call void @llvm.memcpy.p1.p0.i32(ptr addrspace(1) align 4 %field, ptr align 4 %in, i32 8, i1 false)
; CHECK: call void @llvm.memcpy.p0.p1.i32(ptr align 4 %out, ptr addrspace(1) align 4 %field, i32 8, i1 false)
define i32 @field_copy(ptr addrspace(1) %ref, i32 %len) gc "cangjie" {
entry:
  %in = alloca %Slice, align 4
  %out = alloca %Slice, align 4
  store ptr addrspace(1) %ref, ptr %in, align 4
  %in.len = getelementptr inbounds i8, ptr %in, i32 4
  store i32 %len, ptr %in.len, align 4
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Holder.ti, i32 32)
  %field = getelementptr inbounds i8, ptr addrspace(1) %obj, i32 20
  call void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1) %obj, ptr addrspace(1) %field, ptr %in, i32 8)
  call void @llvm.cj.gcread.struct.i32(ptr %out, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 8)
  %out.len = getelementptr inbounds i8, ptr %out, i32 4
  %r = load i32, ptr %out.len, align 4
  ret i32 %r
}

!0 = !{%ObjLayout.Holder undef}
