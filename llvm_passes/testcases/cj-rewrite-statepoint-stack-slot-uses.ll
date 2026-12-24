; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s
; Aggregate loads and atomics read a stack slot after the call, so the slot's
; references must be recorded at the call.
target triple = "x86_64-unknown-linux-gnu"

declare void @may_gc() gc "cangjie"

; CHECK-LABEL: @aggregate_load(
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
define i32 @aggregate_load(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca { ptr addrspace(1), i32 }, align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  call void @may_gc()
  %v = load { ptr addrspace(1), i32 }, ptr %slot, align 8
  %r = extractvalue { ptr addrspace(1), i32 } %v, 1
  ret i32 %r
}

; Only the loaded field is live.
; CHECK-LABEL: @partial_load(
; CHECK: [[F:%field.*]] = getelementptr inbounds i8, ptr %slot, i64 16
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr [[F]])
define i32 @partial_load(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca { ptr addrspace(1), i64, { ptr addrspace(1), i32 } }, align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  %f = getelementptr inbounds i8, ptr %slot, i64 16
  store ptr addrspace(1) %p, ptr %f, align 8
  call void @may_gc()
  %v = load { ptr addrspace(1), i32 }, ptr %f, align 8
  %r = extractvalue { ptr addrspace(1), i32 } %v, 1
  ret i32 %r
}

; CHECK-LABEL: @rmw(
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
define ptr addrspace(1) @rmw(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca { ptr addrspace(1), i32 }, align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  call void @may_gc()
  %r = atomicrmw xchg ptr %slot, ptr addrspace(1) null seq_cst
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @cas(
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
define ptr addrspace(1) @cas(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca ptr addrspace(1), align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  call void @may_gc()
  %r = cmpxchg ptr %slot, ptr addrspace(1) null, ptr addrspace(1) null seq_cst seq_cst
  %v = extractvalue { ptr addrspace(1), i1 } %r, 0
  ret ptr addrspace(1) %v
}

; A cmpxchg may leave the slot unchanged, so it must not end the liveness of the
; value stored before the first call.
; CHECK-LABEL: @cas_is_not_a_kill(
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
; CHECK: cmpxchg
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
define ptr addrspace(1) @cas_is_not_a_kill(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca ptr addrspace(1), align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  call void @may_gc()
  %r = cmpxchg ptr %slot, ptr addrspace(1) null, ptr addrspace(1) null seq_cst seq_cst
  call void @may_gc()
  %v = load ptr addrspace(1), ptr %slot, align 8
  ret ptr addrspace(1) %v
}
