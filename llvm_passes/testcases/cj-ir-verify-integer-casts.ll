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

; A pointer outside addrspace(1) is as invisible to the collector as an integer.
; CHECK: invariant C (gc-pointer-integer-cast) violated in function 'raw_pointer': integer copy of a managed reference escapes
; CHECK-NEXT: %int = ptrtoint
define i8 @raw_pointer(ptr addrspace(1) %p) gc "cangjie" {
  %int = ptrtoint ptr addrspace(1) %p to i64
  %raw = inttoptr i64 %int to ptr
  call void @collect()
  %v = load i8, ptr %raw
  ret i8 %v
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
