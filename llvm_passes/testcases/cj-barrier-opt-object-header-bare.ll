; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; A copy to the object itself starts at the 8-byte header, so 16 bytes end
; before the reference at payload offset 8 and need no barrier.
target triple = "x86_64-unknown-linux-gnu"

%ObjLayout.C = type { i64, ptr addrspace(1), i64 }

declare ptr addrspace(1) @make()
declare void @llvm.memcpy.p1.p0.i64(ptr addrspace(1), ptr, i64, i1)

define void @f(ptr %src) gc "cangjie" {
; CHECK-LABEL: @f(
; CHECK: call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %obj, ptr %src, i64 16, i1 false)
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %obj, ptr %src, i64 16, i1 false)
  ret void
}

!0 = !{%ObjLayout.C undef}
