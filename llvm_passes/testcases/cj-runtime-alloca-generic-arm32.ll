; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s

; An ARM32 stack box has the 8-byte object header and the 8-byte object
; alignment, although its members are only 4-byte aligned.

target datalayout = "e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64"
target triple = "armv7-unknown-linux-gnueabihf"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Pair = type { i32, i32 }

@Pair.ti = external global %TypeInfo, !RelatedType !0 #0

declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare void @fill(ptr addrspace(1) noalias sret(i8), ptr) gc "cangjie"

; CHECK-LABEL: @struct_box(
; CHECK: [[BOX:%.*]] = alloca { ptr, i32, %Pair }, align 8
; CHECK: [[DATA:%.*]] = getelementptr i8, ptr [[BOX]], i32 8
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 8 [[DATA]], i8 0, i64 8, i1 false)
define void @struct_box() gc "cangjie" {
entry:
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Pair.ti, i32 8)
  call void @fill(ptr addrspace(1) noalias sret(i8) %box, ptr @Pair.ti)
  ret void
}

!0 = !{%Pair undef}

attributes #0 = { "CFileKlass" "NotModifiableClass" }
