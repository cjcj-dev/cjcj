; RUN: split-file %s %t
; RUN: not --crash opt -passes=cj-scalarize-gc-vectors -disable-output %t/struct.ll 2>&1 | FileCheck %s --check-prefix=STRUCT
; RUN: not --crash opt -passes=cj-scalarize-gc-vectors -disable-output %t/array.ll 2>&1 | FileCheck %s --check-prefix=ARRAY
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/vector.ll 2>&1 | FileCheck %s --check-prefix=GUARD
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/struct.ll 2>&1 | FileCheck %s --check-prefix=GUARD
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/array.ll 2>&1 | FileCheck %s --check-prefix=GUARD
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/nested.ll 2>&1 | FileCheck %s --check-prefix=GUARD
;
; Only the stack slot holds the reference across collection. No vector SSA
; value reaches the safepoint, even when scalarization is bypassed.
; STRUCT: aggregate alloca containing GC pointer vector in struct_slot
; ARRAY: aggregate alloca containing GC pointer vector in array_slot
; GUARD: Unscalarized GC pointer vector alloca in {{(vector|struct|array|nested)}}_slot. Run cj-scalarize-gc-vectors

;--- struct.ll
declare void @collect() gc "cangjie"
define ptr addrspace(1) @struct_slot(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca { <2 x ptr addrspace(1)> }
  store ptr addrspace(1) %p, ptr %slot
  call void @collect()
  %r = load ptr addrspace(1), ptr %slot
  ret ptr addrspace(1) %r
}

;--- array.ll
declare void @collect() gc "cangjie"
define ptr addrspace(1) @array_slot(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca [2 x <2 x ptr addrspace(1)>]
  store ptr addrspace(1) %p, ptr %slot
  call void @collect()
  %r = load ptr addrspace(1), ptr %slot
  ret ptr addrspace(1) %r
}

;--- vector.ll
declare void @collect() gc "cangjie"
define ptr addrspace(1) @vector_slot(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca <2 x ptr addrspace(1)>
  store ptr addrspace(1) %p, ptr %slot
  call void @collect()
  %r = load ptr addrspace(1), ptr %slot
  ret ptr addrspace(1) %r
}

;--- nested.ll
; Check all blocks, even in a function without calls.
define void @nested_slot() gc "cangjie" {
  br label %next
next:
  %slot = alloca { [2 x <2 x ptr addrspace(1)>] }
  ret void
}
