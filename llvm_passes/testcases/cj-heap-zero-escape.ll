; RUN: opt -passes='cj-partial-escape-analysis,verify' -S %s | FileCheck %s
; RUN: opt -passes='cj-runtime-lowering,verify' -S %s | FileCheck %s

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @llvm.memset.p1.i64(ptr addrspace(1), i8, i64, i1)
declare void @mutate({ptr addrspace(1)})
declare void @mutate_int(i64)
declare void @mutate_vec(<2 x ptr addrspace(1)>)

define ptr addrspace(1) @aggregate_escape(ptr %slot) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @aggregate_escape(
; CHECK: call void @llvm.memset
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr null, i32 16)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %a = insertvalue {ptr addrspace(1)} poison, ptr addrspace(1) %field, 0
  call void @mutate({ptr addrspace(1)} %a)
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret ptr addrspace(1) %obj
}

define ptr addrspace(1) @vector_escape(ptr %slot) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @vector_escape(
; CHECK: call void @llvm.memset
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr null, i32 16)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %v = insertelement <2 x ptr addrspace(1)> poison, ptr addrspace(1) %obj, i32 0
  call void @mutate_vec(<2 x ptr addrspace(1)> %v)
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret ptr addrspace(1) %obj
}

define ptr addrspace(1) @integer_escape(ptr %slot) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @integer_escape(
; CHECK: call void @llvm.memset
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr null, i32 16)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %bits = ptrtoint ptr addrspace(1) %obj to i64
  call void @mutate_int(i64 %bits)
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret ptr addrspace(1) %obj
}

define ptr addrspace(1) @stored_escape(ptr %slot) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @stored_escape(
; CHECK: call void @llvm.memset
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr null, i32 16)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %field, ptr %slot
  %alias = load ptr addrspace(1), ptr %slot
  store i64 42, ptr addrspace(1) %alias
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret ptr addrspace(1) %obj
}

define ptr addrspace(1) @atomic_write(ptr %slot) gc "cangjie" {
; CHECK-LABEL: define ptr addrspace(1) @atomic_write(
; CHECK: call void @llvm.memset
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr null, i32 16)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %old = atomicrmw add ptr addrspace(1) %field, i64 42 monotonic
  call void @llvm.memset.p1.i64(ptr addrspace(1) %field, i8 0, i64 8, i1 false)
  ret ptr addrspace(1) %obj
}
