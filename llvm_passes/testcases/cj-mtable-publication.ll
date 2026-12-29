; RUN: opt -passes='cangjie-o2,verify' -S %s | FileCheck %s
@itf = external global i8
declare ptr @CJ_MCC_GetMTable(ptr, ptr) "cj-runtime"

define ptr @lookup(ptr addrspace(1) %obj, i1 %again) gc "cangjie" {
; CHECK-LABEL: define ptr @lookup(
; CHECK: load atomic ptr, ptr {{.*}} acquire
; CHECK: getelementptr i8, ptr %ti, i64 80
; CHECK: load i64
  br label %loop
loop:
  %ti = load ptr, ptr addrspace(1) %obj
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @itf), !cj.object.mtable !1
  br i1 %again, label %loop, label %exit
exit:
  ret ptr %mt
}
!llvm.module.flags = !{!0}
!0 = !{i32 1, !"CJ.NativeRuntimeABI", i32 1}
!1 = !{}
