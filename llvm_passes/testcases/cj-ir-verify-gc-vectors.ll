; RUN: not opt -passes=cj-ir-verify -disable-output %s 2>&1 | FileCheck %s
; RUN: opt -passes='cj-scalarize-gc-vectors,cj-ir-verify' -disable-output %s

; Invariant A. cj-scalarize-gc-vectors removes every vector reported here.

; CHECK: cj-ir-verify: invariant A (gc-pointer-vector) violated in function 'vector_store': vector of GC pointers used as an operand
; CHECK-NEXT: store <2 x ptr addrspace(1)>
define void @vector_store(ptr addrspace(1) %p) gc "cangjie" {
  store <2 x ptr addrspace(1)> zeroinitializer, ptr addrspace(1) %p
  ret void
}

; CHECK: cj-ir-verify: invariant A (gc-pointer-vector) violated in function 'vector_load': vector of GC pointers in SSA form
; CHECK-NEXT: %v = load <2 x ptr addrspace(1)>
; CHECK: violated in function 'vector_load': vector of GC pointers used as an operand
; CHECK-NEXT: %r = extractelement
define ptr addrspace(1) @vector_load(ptr addrspace(1) %p) gc "cangjie" {
  %v = load <2 x ptr addrspace(1)>, ptr addrspace(1) %p
  %r = extractelement <2 x ptr addrspace(1)> %v, i32 1
  ret ptr addrspace(1) %r
}

; Functions that the collector does not scan are not checked.
; CHECK-NOT: violated
define void @not_managed(ptr addrspace(1) %p) {
  store <2 x ptr addrspace(1)> zeroinitializer, ptr addrspace(1) %p
  ret void
}

; CHECK: cj-ir-verify: 3 invariant violation(s) in module
