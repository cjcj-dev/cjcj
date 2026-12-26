; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; A fresh allocation may omit only the heap-domain barrier check before the
; first safepoint. The backend still emits a store-good colored store.
target triple = "x86_64-unknown-linux-gnu"

@TypeInfo = external global i8

declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @poll()

define void @fresh(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh(
; CHECK: @llvm.cj.gcwrite.ref{{.*}}!cj.barrier.elided ![[ELIDED:[0-9]+]]
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @after_poll(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @after_poll(
; CHECK: @llvm.cj.gcwrite.ref{{[^\n]*}}%field, i32 1)
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @poll()
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @nonfresh(ptr addrspace(1) %obj, ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @nonfresh(
; CHECK: @llvm.cj.gcwrite.ref{{[^\n]*}}%field, i32 1)
; CHECK-NOT: cj.barrier.elided
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @different_field(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @different_field(
; CHECK: @llvm.cj.gcwrite.ref{{[^\n]*}}%field, i32 1)
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %other = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %other, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @fresh_raw_store(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_raw_store(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %field,{{.*}}!cj.barrier.elided ![[ELIDED]]
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %value, ptr addrspace(1) %field
  ret void
}

define void @fresh_raw_after_poll(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_raw_after_poll(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %field
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @poll()
  store ptr addrspace(1) %value, ptr addrspace(1) %field
  ret void
}

define void @fresh_raw_branch_poll(ptr addrspace(1) %value, i1 %cond) gc "cangjie" {
; CHECK-LABEL: define void @fresh_raw_branch_poll(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %field
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  br i1 %cond, label %poll, label %store

poll:
  call void @poll()
  br label %store

store:
  store ptr addrspace(1) %value, ptr addrspace(1) %field
  ret void
}

define void @fresh_raw_unknown_strength(ptr addrspace(1) %value, i32 %strength) gc "cangjie" {
; CHECK-LABEL: define void @fresh_raw_unknown_strength(
; CHECK: @llvm.cj.gcwrite.ref{{.*}}%field, i32 %strength)
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 %strength)
  ret void
}

; CHECK: ![[ELIDED]] = !{}
