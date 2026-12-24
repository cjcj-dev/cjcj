; RUN: opt -passes='function(sroa,cj-bool-slot-opt,instcombine)' -S < %s | FileCheck %s
; RUN: opt -passes=cangjie-o2 -S < %s | FileCheck %s --check-prefix=O2

; Copying an aggregate makes SROA read its Bool fields as i8 while codegen
; writes them as i1. The access widths must agree before SROA can promote the
; field and expose a constant flag. The types and offsets do not change.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%Range = type { i64, i64, i1, i1 }

declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @escape(ptr)

; The bound flag of a literal range is known after the copy.
; CHECK-LABEL: define i64 @constant_flag(
; CHECK-NOT: alloca
; CHECK: ret i64 8
; O2-LABEL: define {{.*}}i64 @constant_flag(
; O2-NOT: alloca
; O2: ret i64 8
define i64 @constant_flag(i64 %len) {
  %literal = alloca %Range, align 8
  %range = alloca %Range, align 8
  %flag = getelementptr inbounds %Range, ptr %literal, i32 0, i32 2
  store i1 true, ptr %flag, align 8
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %range, ptr align 8 %literal, i64 24, i1 false)
  %copied = getelementptr inbounds %Range, ptr %range, i32 0, i32 2
  %has.end = load i1, ptr %copied, align 8
  %end = select i1 %has.end, i64 8, i64 %len
  ret i64 %end
}

; A flag that is only known at run time leaves memory too.
; CHECK-LABEL: define i64 @variable_flag(
; CHECK-NOT: alloca
; CHECK: select i1 %known, i64 8, i64 %len
define i64 @variable_flag(i1 %known, i64 %len) {
  %literal = alloca %Range, align 8
  %range = alloca %Range, align 8
  %flag = getelementptr inbounds %Range, ptr %literal, i32 0, i32 3
  store i1 %known, ptr %flag, align 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %range, ptr align 8 %literal, i64 24, i1 false)
  %copied = getelementptr inbounds %Range, ptr %range, i32 0, i32 3
  %has.end = load i1, ptr %copied, align 1
  %end = select i1 %has.end, i64 8, i64 %len
  ret i64 %end
}

; Memory that other code can see keeps its accesses.
; CHECK-LABEL: define i8 @escaped(
; CHECK: store i1 %v, ptr %slot
define i8 @escaped(i1 %v) {
  %slot = alloca i8, align 1
  store i1 %v, ptr %slot, align 1
  call void @escape(ptr %slot)
  %byte = load i8, ptr %slot, align 1
  ret i8 %byte
}

; CHECK-LABEL: define i8 @caller_memory(
; CHECK: store i1 %v, ptr %slot
define i8 @caller_memory(ptr %slot, i1 %v) {
  store i1 %v, ptr %slot, align 1
  %byte = load i8, ptr %slot, align 1
  ret i8 %byte
}

; CHECK-LABEL: define i8 @managed_memory(
; CHECK: store i1 %v, ptr addrspace(1) %slot
define i8 @managed_memory(ptr addrspace(1) %slot, i1 %v) {
  store i1 %v, ptr addrspace(1) %slot, align 1
  %byte = load i8, ptr addrspace(1) %slot, align 1
  ret i8 %byte
}

; Volatile and atomic accesses keep their type.
; CHECK-LABEL: define i8 @volatile_flag(
; CHECK: store volatile i1 %v, ptr %slot
define i8 @volatile_flag(i1 %v) {
  %slot = alloca i8, align 1
  store volatile i1 %v, ptr %slot, align 1
  %byte = load i8, ptr %slot, align 1
  ret i8 %byte
}
