; RUN: opt -passes='cj-tsan,cj-tsan,cj-ir-verify,verify' -S %s | FileCheck %s --implicit-check-not=__tsan_atomic --implicit-check-not=ptrtoint --implicit-check-not=inttoptr --implicit-check-not='call void @CJ_MCC_Tsan'
; RUN: opt -cj-tsan -passes='cangjie-o2,cj-ir-verify<post-statepoint>,verify' %s | llc -mtriple=x86_64-unknown-linux-gnu -O2 -o - | FileCheck %s --check-prefix=ASM

; ASM-LABEL: atomics:
; ASM-DAG: CJ_MCC_AtomicReadReference
; ASM-DAG: CJ_MCC_AtomicWriteReference
; ASM-DAG: CJ_MCC_AtomicSwapReference
; ASM-DAG: CJ_MCC_AtomicCompareAndSwapReference

declare ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.cj.atomic.store(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare ptr addrspace(1) @llvm.cj.atomic.swap(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare i1 @llvm.cj.atomic.compare.swap(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32, i32)

; Run twice to check that retaining the managed operations does not cause
; duplicate instrumentation. A failed CAS must skip the write hook.
define i1 @atomics(ptr addrspace(1) %obj, ptr addrspace(1) %slot, ptr addrspace(1) %v) gc "cangjie" {
; CHECK-LABEL: @atomics(
; CHECK: [[ADDR:%.*]] = addrspacecast ptr addrspace(1) %slot to ptr
; CHECK-NEXT: call void @CJ_MCC_TsanReadMemory(ptr [[ADDR]], i64 8)
; CHECK-NEXT: %old = call ptr addrspace(1) @llvm.cj.atomic.load({{.*}}%slot, i32 2)
; CHECK: call void @CJ_MCC_TsanWriteMemory(
; CHECK-NEXT: call void @llvm.cj.atomic.store({{.*}}%slot, i32 3)
; CHECK: call void @CJ_MCC_TsanReadMemory(
; CHECK: call void @CJ_MCC_TsanWriteMemory(
; CHECK-NEXT: %prev = call ptr addrspace(1) @llvm.cj.atomic.swap({{.*}}%slot, i32 5)
; CHECK: call void @CJ_MCC_TsanReadMemory(
; CHECK-NEXT: %ok = call i1 @llvm.cj.atomic.compare.swap({{.*}}%slot, i32 5, i32 2)
; CHECK-NEXT: br i1 %ok, label %[[WRITE:[0-9]+]], label %[[DONE:[0-9]+]]
; CHECK: [[WRITE]]:
; CHECK: call void @CJ_MCC_TsanWriteMemory(
; CHECK-NEXT: br label %[[DONE]]
; CHECK: [[DONE]]:
; CHECK-NEXT: ret i1 %ok
  %old = call ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 2)
  call void @llvm.cj.atomic.store(ptr addrspace(1) %v, ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 3)
  %prev = call ptr addrspace(1) @llvm.cj.atomic.swap(ptr addrspace(1) %old, ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 5)
  %ok = call i1 @llvm.cj.atomic.compare.swap(ptr addrspace(1) %prev, ptr addrspace(1) %v, ptr addrspace(1) %obj, ptr addrspace(1) %slot, i32 5, i32 2)
  ret i1 %ok
}
