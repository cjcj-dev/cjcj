; RUN: not --crash opt -passes=cj-barrier-opt -disable-output %s 2>&1 | FileCheck %s
; The copy overwrites the reference behind the 8-byte object header and the
; first field, so it needs a barrier. The error names the copy.
target triple = "x86_64-unknown-linux-gnu"

%ObjLayout.C = type { i64, ptr addrspace(1), i64 }

declare ptr addrspace(1) @make()
declare void @llvm.memcpy.p1.p0.i64(ptr addrspace(1), ptr, i64, i1)

; CHECK: Need write barrier in function: f!!!
; CHECK-NEXT: instruction: call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %ref, ptr %src, i64 8, i1 false)
; CHECK-NEXT: operand: %ref = getelementptr i8, ptr addrspace(1) %obj, i64 16
define void @f(ptr %src) gc "cangjie" {
  %obj = call ptr addrspace(1) @make(), !gc_type !0
  %ref = getelementptr i8, ptr addrspace(1) %obj, i64 16
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %ref, ptr %src, i64 8, i1 false)
  ret void
}

!0 = !{%ObjLayout.C undef}
