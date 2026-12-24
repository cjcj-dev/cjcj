; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s
; RUN: opt -passes=cj-rewrite-statepoint -S %s | llc -o /dev/null
; Array slots that hold references must be recorded like struct slots.
target triple = "x86_64-unknown-linux-gnu"

declare void @may_gc() gc "cangjie"

; CHECK-LABEL: @bare_array(
; CHECK: %slot = alloca { [2 x ptr addrspace(1)] }, align 8
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr %slot)
define ptr addrspace(1) @bare_array(ptr addrspace(1) %p, i64 %i) gc "cangjie" {
  %slot = alloca [2 x ptr addrspace(1)], align 8
  store ptr addrspace(1) %p, ptr %slot, align 8
  %second = getelementptr inbounds [2 x ptr addrspace(1)], ptr %slot, i64 0, i64 1
  store ptr addrspace(1) %p, ptr %second, align 8
  call void @may_gc()
  %e = getelementptr inbounds [2 x ptr addrspace(1)], ptr %slot, i64 0, i64 %i
  %r = load ptr addrspace(1), ptr %e, align 8
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @nested_array(
; CHECK: %slot = alloca { [2 x { i64, [2 x ptr addrspace(1)] }] }, align 8
; CHECK: [[F:%field.*]] = getelementptr inbounds i8, ptr %slot, i64 40
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr [[F]])
define ptr addrspace(1) @nested_array(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca [2 x { i64, [2 x ptr addrspace(1)] }], align 8
  %e = getelementptr inbounds i8, ptr %slot, i64 40
  store ptr addrspace(1) %p, ptr %e, align 8
  call void @may_gc()
  %r = load ptr addrspace(1), ptr %e, align 8
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @counted_alloca(
; CHECK: %slot = alloca { [2 x ptr addrspace(1)] }, align 8
; CHECK: [[F:%field.*]] = getelementptr inbounds i8, ptr %slot, i64 8
; CHECK: @llvm.cj.gc.statepoint{{.*}}"struct-live"(ptr [[F]])
define ptr addrspace(1) @counted_alloca(ptr addrspace(1) %p) gc "cangjie" {
  %slot = alloca ptr addrspace(1), i32 2, align 8
  %e = getelementptr inbounds i8, ptr %slot, i64 8
  store ptr addrspace(1) %p, ptr %e, align 8
  call void @may_gc()
  %r = load ptr addrspace(1), ptr %e, align 8
  ret ptr addrspace(1) %r
}

; An array without references is left alone.
; CHECK-LABEL: @plain_array(
; CHECK: alloca [2 x i64], align 8
; CHECK-NOT: "struct-live"
; CHECK: ret i64
define i64 @plain_array() gc "cangjie" {
  %slot = alloca [2 x i64], align 8
  store i64 1, ptr %slot, align 8
  call void @may_gc()
  %r = load i64, ptr %slot, align 8
  ret i64 %r
}

; Zero-length array allocas hold no references and are left unwrapped.
; CHECK-LABEL: @zero_length_array(
; CHECK: %slot = alloca [0 x ptr addrspace(1)], align 8
; CHECK-NOT: "struct-live"
; CHECK: ret void
define void @zero_length_array() gc "cangjie" {
  %slot = alloca [0 x ptr addrspace(1)], align 8
  call void @may_gc()
  ret void
}

; CHECK-LABEL: @zero_counted_alloca(
; CHECK: %slot = alloca ptr addrspace(1), i32 0, align 8
; CHECK-NOT: "struct-live"
; CHECK: ret void
define void @zero_counted_alloca() gc "cangjie" {
  %slot = alloca ptr addrspace(1), i32 0, align 8
  call void @may_gc()
  ret void
}
