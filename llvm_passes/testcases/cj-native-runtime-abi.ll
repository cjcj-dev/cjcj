; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s
; The class reader only touches the header. Statistics still belong to the
; active collector, not the independent rt_api control slab.
target triple = "x86_64-unknown-linux-gnu"

declare ptr @llvm.cj.get.obj.klass(ptr addrspace(1))
declare i64 @llvm.cj.get.gc.count.i64()

; CHECK-LABEL: define ptr @klass(
; CHECK: [[ADDR:%.*]] = call i64 asm sideeffect "", "=r,0"(ptr addrspace(1) %obj)
; CHECK: call ptr @_CN6rt_api16rtApiGetObjClassHm(i64 [[ADDR]]){{$}}
; CHECK: call i64 @CJ_MCC_GetGCCount()
; CHECK: declare ptr @_CN6rt_api16rtApiGetObjClassHm(i64) #[[ATTR:[0-9]+]] gc "cangjie"
; CHECK: attributes #[[ATTR]] = { "gc-leaf-function" }
define ptr @klass(ptr addrspace(1) %obj) gc "cangjie" {
  %k = call ptr @llvm.cj.get.obj.klass(ptr addrspace(1) nonnull %obj) memory(inaccessiblemem: readwrite)
  %n = call i64 @llvm.cj.get.gc.count.i64()
  ret ptr %k
}

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.NativeRuntimeABI", i32 1}
