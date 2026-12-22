; RUN: opt -passes=cj-rssce -S < %s | FileCheck %s

; A managed reference must stay in addrspace(1): the collector does not see, and
; cannot update, a pointer cast to addrspace(0).

%S = type { i64, i64 }
%Ref = type { ptr addrspace(1) }

declare i64 @reads(ptr captures(none)) nounwind willreturn memory(read)
declare i64 @reads_gc(ptr addrspace(1) captures(none)) nounwind willreturn memory(read)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memcpy.p0.p1.i64(ptr, ptr addrspace(1), i64, i1)

; CHECK-LABEL: define i64 @source(
; CHECK-NOT: addrspacecast
; CHECK: call i64 @reads(ptr %tmp)
; CHECK-NEXT: ret i64
define i64 @source(ptr addrspace(1) %obj) gc "cangjie" {
  %outer = alloca %Ref
  %holder = alloca %Ref
  %tmp = alloca %S
  store ptr addrspace(1) %obj, ptr %outer
  call void @llvm.memcpy.p0.p0.i64(ptr %holder, ptr %outer, i64 8, i1 false)
  %ref = load ptr addrspace(1), ptr %holder
  call void @llvm.memcpy.p0.p1.i64(ptr %tmp, ptr addrspace(1) %ref, i64 16, i1 false)
  %r = call i64 @reads(ptr %tmp)
  ret i64 %r
}

; CHECK-LABEL: define i64 @dest(
; CHECK: [[ARG:%.*]] = addrspacecast ptr %c2 to ptr addrspace(1)
; CHECK-NOT: addrspacecast
; CHECK: call i64 @reads_gc(ptr addrspace(1) [[ARG]])
define i64 @dest(ptr addrspace(1) %x) gc "cangjie" {
  %c1 = alloca %S
  %c2 = alloca %S
  call void @llvm.memcpy.p0.p1.i64(ptr %c1, ptr addrspace(1) %x, i64 16, i1 false)
  call void @llvm.memcpy.p0.p1.i64(ptr %c2, ptr addrspace(1) %x, i64 16, i1 false)
  %arg = addrspacecast ptr %c2 to ptr addrspace(1)
  %r = call i64 @reads_gc(ptr addrspace(1) %arg)
  ret i64 %r
}
