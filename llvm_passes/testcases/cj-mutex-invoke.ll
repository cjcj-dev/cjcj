; RUN: opt -passes='function(cj-simple-opt)' -verify-each -S %s | FileCheck %s

target triple = "x86_64-w64-mingw32"

declare void @CJ_MCC_MutexLock(ptr addrspace(1))
declare i32 @personality(...)

; Retargeting the call must preserve the unwind edge and operand bundles.
define void @lock(ptr addrspace(1) %m) gc "cangjie" personality ptr @personality {
; CHECK-LABEL: define void @lock(
; CHECK: invoke void @CJMutexLockStub(ptr addrspace(1) %m) [ "deopt"(i32 42) ]
; CHECK-NEXT: to label %done unwind label %cleanup
entry:
  invoke void @CJ_MCC_MutexLock(ptr addrspace(1) %m) [ "deopt"(i32 42) ]
          to label %done unwind label %cleanup
done:
  ret void
cleanup:
  %ex = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %ex
}

; CHECK-LABEL: define internal void @CJMutexLockStub(
; CHECK-SAME: gc "cangjie"
; CHECK: call i64 @llvm.cj.get.thread.id()
; CHECK: call void @CJ_MCC_MutexLockSlowPath(
