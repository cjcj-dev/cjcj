; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; A source range that touches the 8-byte object header is not described by the
; payload layout, so it cannot prove that the write barrier is unnecessary.
target triple = "x86_64-unknown-linux-gnu"

%ObjLayout.C = type { i64, i64, ptr addrspace(1) }

declare ptr addrspace(1) @make()
declare void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i64)

define void @bare(ptr addrspace(1) %base, ptr addrspace(1) %dst) gc "cangjie" {
; CHECK-LABEL: @bare(
; CHECK: call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %obj, i64 8)
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %obj, i64 8)
  ret void
}

define void @straddle(ptr addrspace(1) %base, ptr addrspace(1) %dst) gc "cangjie" {
; CHECK-LABEL: @straddle(
; CHECK: call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %src, i64 8)
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  %src = getelementptr i8, ptr addrspace(1) %obj, i64 4
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %src, i64 8)
  ret void
}

define void @negative(ptr addrspace(1) %base, ptr addrspace(1) %dst) gc "cangjie" {
; CHECK-LABEL: @negative(
; CHECK: call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %src, i64 8)
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  %src = getelementptr i8, ptr addrspace(1) %obj, i64 -8
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %src, i64 8)
  ret void
}

; Behind the header, the same layout proves that only an integer is copied.
define void @payload(ptr addrspace(1) %base, ptr addrspace(1) %dst) gc "cangjie" {
; CHECK-LABEL: @payload(
; CHECK-NOT: call void @llvm.cj.gcwrite.struct
; CHECK: call void @llvm.memcpy
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  %src = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %base, ptr addrspace(1) %dst, ptr addrspace(1) %src, i64 8)
  ret void
}

!0 = !{%ObjLayout.C undef}
