; RUN: opt -passes=cj-barrier-opt,verify -S %s | FileCheck %s

@ti = external global i8
declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare void @poll()

; The worklist visits fast first. The header cannot be finalized until slow
; contributes its safepoint, even though the loop itself is call-free.
define void @diamond(i1 %cond, i1 %again, ptr addrspace(1) %v) gc "cangjie" {
; CHECK-LABEL: @diamond(
; CHECK: store ptr addrspace(1) %v, ptr addrspace(1) %slot
; CHECK-NOT: !cj.barrier.elided
; CHECK: ret void
entry:
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @ti, i32 24)
  br i1 %cond, label %slow, label %fast
slow:
  call void @poll()
  br label %loop
fast:
  br label %loop
loop:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %v, ptr addrspace(1) %slot
  br i1 %again, label %loop, label %exit
exit:
  ret void
}

; With neither path polling, retrying the header should still prove freshness.
define void @no_poll(i1 %cond, i1 %again, ptr addrspace(1) %v) gc "cangjie" {
; CHECK-LABEL: @no_poll(
; CHECK: store ptr addrspace(1) %v, ptr addrspace(1) %slot, {{.*}}!cj.barrier.elided
entry:
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @ti, i32 24)
  br i1 %cond, label %left, label %right
left:
  br label %loop
right:
  br label %loop
loop:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %v, ptr addrspace(1) %slot
  br i1 %again, label %loop, label %exit
exit:
  ret void
}
