; RUN: opt -passes='function(cj-generic-intrinsic-opt),verify' -S %s | FileCheck %s

@root = global { ptr, ptr addrspace(1) } zeroinitializer
declare void @llvm.cj.gcwrite.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.cj.gcread.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.cj.assign.generic(ptr addrspace(1), ptr addrspace(1), ptr)

; AS0 alone does not prove that either end is stack storage.
define void @external_slots(ptr %arg, ptr %p, ptr %ti, i32 %size) gc "cangjie" {
; CHECK-LABEL: @external_slots(
; CHECK: call void @llvm.cj.gcwrite.generic({{.*}}%global, ptr addrspace(1) %local,
; CHECK: call void @llvm.cj.gcread.generic({{.*}}%argument,
; CHECK: call void @llvm.cj.assign.generic({{.*}}%loaded,
  %a = alloca { ptr, ptr addrspace(1) }
  %raw = load ptr, ptr %p
  %loaded = addrspacecast ptr %raw to ptr addrspace(1)
  %argument = addrspacecast ptr %arg to ptr addrspace(1)
  %global = addrspacecast ptr @root to ptr addrspace(1)
  %local = addrspacecast ptr %a to ptr addrspace(1)
  call void @llvm.cj.gcwrite.generic(ptr addrspace(1) null, ptr addrspace(1) %global, ptr addrspace(1) %local, i32 %size)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %local, ptr addrspace(1) null, ptr addrspace(1) %argument, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %local, ptr addrspace(1) %loaded, ptr %ti)
  ret void
}

define void @stack_copy(i32 %size) gc "cangjie" {
; CHECK-LABEL: @stack_copy(
; CHECK: call void @llvm.memcpy
  %a = alloca { ptr, ptr addrspace(1) }
  %b = alloca ptr addrspace(1)
  %src = addrspacecast ptr %a to ptr addrspace(1)
  %dst = addrspacecast ptr %b to ptr addrspace(1)
  call void @llvm.cj.gcwrite.generic(ptr addrspace(1) null, ptr addrspace(1) %dst, ptr addrspace(1) %src, i32 %size)
  ret void
}
