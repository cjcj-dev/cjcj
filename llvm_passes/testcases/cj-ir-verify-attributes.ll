; RUN: not opt -passes=cj-ir-verify -disable-output %s 2>&1 | FileCheck %s

; Invariant E.

@root = global ptr addrspace(1) null

declare void @llvm.cj.gcwrite.static.ref(ptr addrspace(1), ptr)

; CHECK: cj-ir-verify: invariant E (mutation-attributes) violated in function 'readonly_barrier': write barrier is marked as not writing memory
; CHECK-NEXT: call void @llvm.cj.gcwrite.static.ref
define void @readonly_barrier(ptr addrspace(1) %v) gc "cangjie" {
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %v, ptr @root) memory(read)
  ret void
}

; CHECK: invariant E (mutation-attributes) violated in function 'readonly_receiver': store through a readonly argument
; CHECK-NEXT: store ptr addrspace(1) %v, ptr addrspace(1) %slot
define void @readonly_receiver(ptr addrspace(1) readonly %obj, ptr addrspace(1) %v) gc "cangjie" {
  %slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %v, ptr addrspace(1) %slot
  ret void
}
; CHECK: cj-ir-verify: 2 invariant violation(s) in module
