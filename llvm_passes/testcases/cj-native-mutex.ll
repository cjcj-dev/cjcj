; RUN: opt -passes='function(cj-simple-opt)' -S < %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

declare i64 @_CN7rt_sync17syncLiveMutexLockHm(i64) gc "cangjie"
declare void @CJ_MCC_MutexLock(ptr addrspace(1))
@CJ_GGetTlsFunc = external global ptr

; CHECK-LABEL: define void @native(
; CHECK: call void @CJNativeMutexLockStub(ptr addrspace(1) %m)
; CHECK-NOT: CJ_GGetTlsFunc
; CHECK: ret void
define void @native(ptr addrspace(1) %m) gc "cangjie" {
  %addr = call i64 asm sideeffect "", "=r,0"(ptr addrspace(1) %m)
  call i64 @_CN7rt_sync17syncLiveMutexLockHm(i64 %addr)
  %tls = load ptr, ptr @CJ_GGetTlsFunc
  %carrier = call ptr %tls()
  call void asm sideeffect "movq $0, %r15", "r,~{memory}"(ptr %carrier)
  call void asm sideeffect "", "r"(ptr addrspace(1) %m)
  ret void
}

; CHECK-LABEL: define void @raw(
; CHECK: call i64 @_CN7rt_sync17syncLiveMutexLockHm(i64 %m)
define void @raw(i64 %m) gc "cangjie" {
  call i64 @_CN7rt_sync17syncLiveMutexLockHm(i64 %m)
  ret void
}

; CHECK-LABEL: define void @legacy(
define void @legacy(ptr addrspace(1) %m) gc "cangjie" {
  call void @CJ_MCC_MutexLock(ptr addrspace(1) %m)
  ret void
}

; CHECK-LABEL: define internal void @CJNativeMutexLockStub(
; CHECK: cmpxchg
; CHECK: br i1 %success, label %if.then, label %if.else
; CHECK-LABEL: if.then:
; CHECK-NOT: CJ_GGetTlsFunc
; CHECK: ret void
; CHECK-LABEL: if.else:
; CHECK: [[ADDR:%.*]] = call i64 asm sideeffect "", "=r,0"(ptr addrspace(1)
; CHECK-NEXT: call i64 @_CN7rt_sync25syncLiveMutexLockSlowPathHm(i64 [[ADDR]])
; CHECK: [[TLS:%.*]] = load ptr, ptr @CJ_GGetTlsFunc
; CHECK-NEXT: [[GET:%.*]] = call ptr [[TLS]]()
; CHECK-NEXT: call void asm sideeffect "movq $0, %r15", "r,~{memory}"(ptr [[GET]])
; CHECK: declare i64 @_CN7rt_sync25syncLiveMutexLockSlowPathHm(i64) gc "cangjie"
; CHECK: call void @CJ_MCC_MutexLockSlowPath(
