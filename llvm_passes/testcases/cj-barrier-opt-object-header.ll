; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; Object layouts describe the payload, while offsets from the object count its
; 8-byte header as well. These copies write only the integers around %ref.
target triple = "x86_64-unknown-linux-gnu"

%ObjLayout.C = type { i64, ptr addrspace(1), i64 }

declare ptr addrspace(1) @make()
declare void @llvm.memcpy.p1.p0.i64(ptr addrspace(1), ptr, i64, i1)

define void @f(ptr %src) gc "cangjie" {
; CHECK-LABEL: @f(
; CHECK-COUNT-2: call void @llvm.memcpy.p1.p0.i64(
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  %first = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %first, ptr %src, i64 8, i1 false)
  %last = getelementptr i8, ptr addrspace(1) %obj, i64 24
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %last, ptr %src, i64 8, i1 false)
  ret void
}

!0 = !{%ObjLayout.C undef}
