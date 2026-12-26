; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; A fresh allocation may omit only the heap-domain barrier check before the
; first safepoint. The backend still emits a store-good colored store.
target triple = "x86_64-unknown-linux-gnu"

@TypeInfo = external global i8

declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)
declare ptr addrspace(1) @llvm.cj.malloc.local.object(ptr, i32)
declare ptr addrspace(1) @CJ_MCC_NewLocalObject(ptr, i32)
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

define void @local_intrinsic_store(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @local_intrinsic_store(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %field
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.local.object(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %value, ptr addrspace(1) %field
  ret void
}

define void @local_runtime_store(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @local_runtime_store(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %field
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @CJ_MCC_NewLocalObject(ptr @TypeInfo, i32 24)
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store ptr addrspace(1) %value, ptr addrspace(1) %field
  ret void
}

define void @fresh_header_barrier(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_header_barrier(
; CHECK: @llvm.cj.gcwrite.ref{{.*}}%obj, i32 1)
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %obj, ptr addrspace(1) %obj, i32 1)
  ret void
}

define void @fresh_array_header_barrier(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_array_header_barrier(
; CHECK: @llvm.cj.gcwrite.ref{{.*}}%field, i32 1)
; CHECK-NOT: cj.barrier.elided
  %array = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @TypeInfo, i64 1, i64 24)
  %field = getelementptr i8, ptr addrspace(1) %array, i64 8
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %array, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @fresh_array_field(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_array_field(
; CHECK: @llvm.cj.gcwrite.ref{{.*}}!cj.barrier.elided ![[ELIDED]]
  %array = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @TypeInfo, i64 1, i64 24)
  %field = getelementptr i8, ptr addrspace(1) %array, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(
      ptr addrspace(1) %value, ptr addrspace(1) %array, ptr addrspace(1) %field, i32 1)
  ret void
}

define void @fresh_raw_header_store(ptr addrspace(1) %value) gc "cangjie" {
; CHECK-LABEL: define void @fresh_raw_header_store(
; CHECK: store ptr addrspace(1) %value, ptr addrspace(1) %obj
; CHECK-NOT: cj.barrier.elided
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @TypeInfo, i32 24)
  store ptr addrspace(1) %value, ptr addrspace(1) %obj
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
