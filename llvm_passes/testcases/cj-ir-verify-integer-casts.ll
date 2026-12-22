; RUN: not opt -passes=cj-ir-verify -disable-output %s 2>&1 | FileCheck %s

; Invariant C.

declare void @collect() gc "cangjie"

; CHECK: cj-ir-verify: invariant C (gc-pointer-integer-cast) violated in function 'round_trip'
; CHECK-NEXT: %{{int|ref}} =
define ptr addrspace(1) @round_trip(ptr addrspace(1) %p) gc "cangjie" {
  %int = ptrtoint ptr addrspace(1) %p to i64
  call void @collect()
  %ref = inttoptr i64 %int to ptr addrspace(1)
  ret ptr addrspace(1) %ref
}

; CHECK: invariant C (gc-pointer-integer-cast) violated in function 'forge'
; CHECK-NEXT: %ref = inttoptr i64 %int to ptr addrspace(1)
define ptr addrspace(1) @forge(i64 %int) gc "cangjie" {
  %ref = inttoptr i64 %int to ptr addrspace(1)
  ret ptr addrspace(1) %ref
}

; CHECK: invariant C (gc-pointer-integer-cast) violated in function 'forge_constant': constant inttoptr used as a managed reference
define void @forge_constant(ptr addrspace(1) %p) gc "cangjie" {
  store ptr addrspace(1) inttoptr (i64 4096 to ptr addrspace(1)), ptr addrspace(1) %p
  ret void
}
; CHECK: invariant violation(s) in module
