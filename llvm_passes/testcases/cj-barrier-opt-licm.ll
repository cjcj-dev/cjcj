; RUN: opt -passes=cj-barrier-opt,verify -S %s | FileCheck %s
; RUN: opt -passes=cj-barrier-opt,cj-rewrite-statepoint,verify -S %s | FileCheck %s --check-prefix=RELOC

declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare void @poll() memory(none)

; A disjoint write to another field is harmless. Move the address and the
; barrier together, keeping the actual read barrier on entry.
define ptr addrspace(1) @invariant(ptr addrspace(1) %obj, i1 %again) gc "cangjie" {
; CHECK-LABEL: @invariant(
; CHECK: entry:
; CHECK: %slot = getelementptr
; CHECK-NEXT: %r = call ptr addrspace(1) @llvm.cj.gcread.ref(
; CHECK-NEXT: br label %loop
; CHECK: loop:
; CHECK-NOT: @llvm.cj.gcread.ref
; CHECK: ret ptr addrspace(1) %r
entry:
  %other = getelementptr i8, ptr addrspace(1) %obj, i64 16
  br label %loop
loop:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  store i64 1, ptr addrspace(1) %other
  br i1 %again, label %loop, label %exit
exit:
  ret ptr addrspace(1) %r
}

define ptr addrspace(1) @managed_load(ptr addrspace(1) %slot, i1 %again) gc "cangjie" {
; CHECK-LABEL: @managed_load(
; CHECK: entry:
; CHECK-NEXT: %r = load ptr addrspace(1)
; CHECK-NEXT: br label %loop
entry:
  br label %loop
loop:
  %r = load ptr addrspace(1), ptr addrspace(1) %slot
  br i1 %again, label %loop, label %exit
exit:
  ret ptr addrspace(1) %r
}

; Even a memory(none) call on just one backedge could change GC phase.
define ptr addrspace(1) @poll_on_backedge(ptr addrspace(1) %obj, i1 %again, i1 %cold) gc "cangjie" {
; RELOC-LABEL: @poll_on_backedge(
; RELOC: loop:
; RELOC: %r = call ptr addrspace(1) @llvm.cj.gcread.ref(
; RELOC: @llvm.cj.gc.statepoint({{.*}}@poll,{{.*}}"gc-live"({{.*}}%r
; RELOC: %r.reloc = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(
; CHECK-LABEL: @poll_on_backedge(
; CHECK: loop:
; CHECK-NEXT: %r = call ptr addrspace(1) @llvm.cj.gcread.ref(
entry:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  br label %loop
loop:
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  br i1 %cold, label %slow, label %latch
slow:
  call void @poll()
  br label %latch
latch:
  br i1 %again, label %loop, label %exit
exit:
  ret ptr addrspace(1) %r
}

define ptr addrspace(1) @overlap(ptr addrspace(1) %obj, i1 %again) gc "cangjie" {
; CHECK-LABEL: @overlap(
; CHECK: loop:
; CHECK-NEXT: %r = call ptr addrspace(1) @llvm.cj.gcread.ref(
entry:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %part = getelementptr i8, ptr addrspace(1) %obj, i64 12
  br label %loop
loop:
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  store i32 0, ptr addrspace(1) %part
  br i1 %again, label %loop, label %exit
exit:
  ret ptr addrspace(1) %r
}

define void @zero_trip(ptr addrspace(1) %obj, i1 %enter) gc "cangjie" {
; CHECK-LABEL: @zero_trip(
; CHECK: body:
; CHECK-NEXT: %r = call ptr addrspace(1) @llvm.cj.gcread.ref(
entry:
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  br label %loop
loop:
  br i1 %enter, label %body, label %exit
body:
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  br label %loop
exit:
  ret void
}
