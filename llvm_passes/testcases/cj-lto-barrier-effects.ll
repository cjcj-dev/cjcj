; RUN: opt -passes=cj-fill-metadata %s -o %t.bc
; RUN: opt -passes='cangjie-lto-postlink<O2>,verify' -S %t.bc | FileCheck %s
; RUN: opt -passes='cangjie-thinlto-postlink<O2>,verify' -S %t.bc | FileCheck %s

; Bitcode loading restores LLVM's default intrinsic attributes. A read
; barrier observes collector state even without a visible argument write.
target triple = "x86_64-unknown-linux-gnu"
declare ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1), ptr addrspace(1))
declare void @observe() memory(read)
; CHECK-LABEL: @read_twice(
; CHECK: @llvm.cj.gcread.weakref(
; CHECK: @observe
; CHECK: @llvm.cj.gcread.weakref(
define i1 @read_twice(ptr addrspace(1) %obj, ptr addrspace(1) %slot) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  call void @observe()
  %b = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}
