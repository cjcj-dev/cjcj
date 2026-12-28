; RUN: opt -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s
;
; The vector is internal to one member of a recursive SCC. Even a prior
; EscapeAnalysis attribute must not make passing %published to it safe.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }

@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

; CHECK-LABEL: define void @scalar(
; CHECK: alloca { ptr, %ObjLayout.N }
; CHECK-NOT: %local = call
; CHECK: %published = call {{.*}}@CJ_MCC_NewObject(
; CHECK: call void @vector(ptr addrspace(1) %published)
define void @scalar(i1 %stop) gc "cangjie" {
entry:
  %local = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %published = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  br i1 %stop, label %exit, label %recurse

recurse:
  call void @vector(ptr addrspace(1) %published)
  br label %exit

exit:
  ret void
}

@roots = global <2 x ptr addrspace(1)> zeroinitializer

; CHECK-LABEL: define void @vector(
; CHECK-NOT: alloca
; CHECK: %untouched = call {{.*}}@CJ_MCC_NewObject(
; CHECK: store <2 x ptr addrspace(1)> %v, ptr @roots
; CHECK: call void @scalar(i1 true)
define void @vector(ptr addrspace(1) %arg) "EscapeAnalysis" gc "cangjie" {
entry:
  %untouched = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %v = insertelement <2 x ptr addrspace(1)> zeroinitializer, ptr addrspace(1) %arg, i32 1
  store <2 x ptr addrspace(1)> %v, ptr @roots
  call void @scalar(i1 true)
  ret void
}

!0 = !{%ObjLayout.N undef}
