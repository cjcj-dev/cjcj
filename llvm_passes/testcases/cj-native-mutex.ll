; RUN: opt -passes='function(cj-simple-opt)' -S < %s | FileCheck %s
; RUN: opt -mtriple=wasm32-unknown-wasi -passes='function(cj-simple-opt)' -S < %s | FileCheck %s --check-prefix=WASM
; RUN: opt -mtriple=x86_64-linux-gnux32 -passes='function(cj-simple-opt)' -S < %s | FileCheck %s --check-prefix=ILP32
; RUN: opt -mtriple=arm64_32-apple-watchos -passes='function(cj-simple-opt)' -S < %s | FileCheck %s --check-prefix=ILP32

; ILP32: call i64 @_CN7rt_sync17syncLiveMutexLockHm(i64 %addr)
; ILP32: call void @CJ_MCC_MutexLock(ptr addrspace(1) %m)
; ILP32-NOT: llvm.cj.get.thread.id

; Only x86-64 and AArch64 select llvm.cj.get.thread.id, so other targets keep
; calling the runtime.
; WASM-NOT: llvm.cj.get.thread.id
; WASM: call void @CJ_MCC_MutexLock(ptr addrspace(1) %m)
; WASM-NOT: llvm.cj.get.thread.id

target triple = "x86_64-unknown-linux-gnu"

; CHECK-NOT: _CN7rt_sync25syncLiveMutexLockSlowPathHm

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
; CHECK: [[TID:%.*]] = call i64 @llvm.cj.get.thread.id()
; CHECK-NEXT: store atomic i64 [[TID]], ptr addrspace(1) {{.*}} release
; CHECK-NEXT: ret void
; CHECK-LABEL: if.else:
; CHECK-NOT: _CN7rt_sync25syncLiveMutexLockSlowPathHm
; CHECK: call void @CJ_MCC_MutexLockSlowPath(ptr addrspace(1) %0)
; CHECK: declare void @CJ_MCC_MutexLockSlowPath(ptr addrspace(1))
; CHECK-NOT: declare void @CJ_MCC_MutexLockSlowPath(ptr addrspace(1)) gc-leaf-function
