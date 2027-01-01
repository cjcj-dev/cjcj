; RUN: opt -passes=cj-barrier-opt,verify -S %s | FileCheck %s

target datalayout = "e-p:64:64-p1:64:64-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%Packed = type <{ i8, ptr addrspace(1) }>
%Nested = type { [2 x { ptr addrspace(1) }] }
%Plain = type { [2 x { ptr }] }
%Header = type { i64, [0 x ptr addrspace(1)] }

declare void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1), ptr addrspace(1), ptr, i64)
declare void @llvm.cj.gcread.struct.i64(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)

; CHECK-LABEL: @packed_field(
; CHECK: @llvm.memcpy.p1.p0.i64(ptr addrspace(1) align 1 %slot, ptr align 16 %src, i64 8
; CHECK: @llvm.memcpy.p0.p1.i64(ptr align 1 %out, ptr addrspace(1) align 1 %slot, i64 8
; CHECK: store ptr addrspace(1) %ref, ptr addrspace(1) %slot, align 1,
define void @packed_field(ptr align 16 %src, ptr %out, ptr addrspace(1) %ref) gc "cangjie" {
  %obj = alloca %Packed, align 16
  %field = getelementptr inbounds %Packed, ptr %obj, i64 0, i32 1
  %slot = addrspacecast ptr %field to ptr addrspace(1)
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) null, ptr addrspace(1) %slot, ptr %src, i64 8)
  call void @llvm.cj.gcread.struct.i64(ptr %out, ptr addrspace(1) null, ptr addrspace(1) %slot, i64 8)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %ref, ptr addrspace(1) null, ptr addrspace(1) %slot, i32 0)
  ret void
}

; Only a known reference-free layout permits eliding the heap barrier.
; CHECK-LABEL: @layouts(
; CHECK: call void @llvm.cj.gcwrite.struct.p0.i64({{.*}}ptr %nested,
; CHECK: call void @llvm.cj.gcwrite.struct.p0.i64({{.*}}ptr %unknown,
; CHECK: @llvm.memcpy.p1.p0.i64(ptr addrspace(1) align 4 %dst, ptr align 1 %plain, i64 16
define void @layouts(ptr addrspace(1) %base, ptr addrspace(1) align 4 %dst, ptr %nested, ptr %unknown, ptr %plain) gc "cangjie" {
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr %nested, i64 16), !AggType !0
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr %unknown, i64 16)
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr %plain, i64 16), !AggType !1
  ret void
}

!0 = !{%Nested undef}
!1 = !{%Plain undef}

; A flexible array contributes no slots to the fixed-size header.
; CHECK-LABEL: @header(
; CHECK: @llvm.memcpy.p1.p0.i64(ptr addrspace(1) align 1 %dst, ptr align 1 %src, i64 8
define void @header(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr %src) gc "cangjie" {
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr %src, i64 8), !AggType !2
  ret void
}

!2 = !{%Header undef}
