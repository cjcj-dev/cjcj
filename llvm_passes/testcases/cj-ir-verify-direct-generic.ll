; RUN: split-file %s %t
; RUN: opt -passes='cangjie-o0,cj-ir-verify<post-statepoint>,verify' -S %t/good.ll | FileCheck %s
; RUN: not opt -passes='cj-ir-verify<post-statepoint>,verify' -disable-output %t/bad.ll 2>&1 | FileCheck %s --check-prefix=BAD

;--- good.ll
target triple = "x86_64-unknown-linux-gnu"
declare void @llvm.cj.gcwrite.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @collect() gc "cangjie"
; CHECK-LABEL: define void @copy(
; CHECK: @llvm.cj.gc.statepoint
; CHECK: [[A:%.*]] = ptrtoint ptr addrspace(1) %{{.*}} to i64
; CHECK-NEXT: [[B:%.*]] = ptrtoint ptr addrspace(1) %{{.*}} to i64
; CHECK-NEXT: [[C:%.*]] = ptrtoint ptr addrspace(1) %{{.*}} to i64
; CHECK-NEXT: call i64 @_CN12rt_zgc_cycle16zMccWriteGenericHmmmm(i64 [[A]], i64 [[B]], i64 [[C]], i64 8)
define void @copy(ptr addrspace(1) %obj, ptr addrspace(1) %dst, ptr addrspace(1) %src) gc "cangjie" {
  call void @collect()
  call void @llvm.cj.gcwrite.generic(ptr addrspace(1) %obj, ptr addrspace(1) %dst, ptr addrspace(1) %src, i32 8)
  ret void
}
!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.CangjieRuntimeABI", i32 1}

;--- bad.ll
target triple = "x86_64-unknown-linux-gnu"
declare i64 @_CN12rt_zgc_cycle16zMccWriteGenericHmmmm(i64, i64, i64, i64) "gc-leaf-function" gc "cangjie"
declare i64 @unknown(i64) "gc-leaf-function" gc "cangjie"
declare void @collect() gc "cangjie"
declare token @llvm.cj.gc.statepoint(i64 immarg, i32 immarg, ptr, i32 immarg, i32 immarg, ...)
; BAD: invariant C {{.*}} 'escaped'
; BAD: invariant C {{.*}} 'size'
; BAD: invariant C {{.*}} 'stale'
define void @escaped(ptr addrspace(1) %p) gc "cangjie" {
  %i = ptrtoint ptr addrspace(1) %p to i64
  call i64 @unknown(i64 %i)
  ret void
}
define void @size(ptr addrspace(1) %p) gc "cangjie" {
  %i = ptrtoint ptr addrspace(1) %p to i64
  call i64 @_CN12rt_zgc_cycle16zMccWriteGenericHmmmm(i64 %i, i64 0, i64 0, i64 %i)
  ret void
}
define void @stale(ptr addrspace(1) %p) gc "cangjie" {
  %i = ptrtoint ptr addrspace(1) %p to i64
  %sp = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @collect, i32 0, i32 0) [ "gc-live"() ]
  call i64 @_CN12rt_zgc_cycle16zMccWriteGenericHmmmm(i64 %i, i64 0, i64 0, i64 8)
  ret void
}
!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.CangjieRuntimeABI", i32 1}
