; RUN: opt -passes='function(cj-simple-opt),verify' -S %s | FileCheck %s
; RUN: opt -cj-spp-reject-unregistered-sret-arg -passes='function(cj-simple-opt),cj-rewrite-statepoint,verify' -S %s | FileCheck %s --check-prefix=ROOT
;
; The two layouts agree at GC offsets 8 and 16, despite the nested array
; and different scalar fields. Forward only direct, aligned, whole slots.

target triple = "x86_64-unknown-linux-gnu"
%A = type { i64, ptr addrspace(1), ptr addrspace(1) }
%B = type { i32, i32, [2 x ptr addrspace(1)] }
%Moved = type { ptr addrspace(1), i64, ptr addrspace(1) }

declare void @produce(ptr noalias captures(none) writeonly sret(%A) align 8) nounwind gc "cangjie"
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

; CHECK-LABEL: define void @forward_arg(
; CHECK-NOT: alloca %A
; CHECK: call void @produce(ptr sret(%A) %out)
; CHECK-NEXT: ret void
; ROOT-LABEL: define void @forward_arg(
; ROOT: @llvm.cj.gc.statepoint{{.*}}@produce{{.*}}ptr sret(%A) %out
define void @forward_arg(ptr noalias sret(%B) align 8 %out) gc "cangjie" {
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  ret void
}

; CHECK-LABEL: define ptr addrspace(1) @forward_local(
; CHECK-NOT: alloca %A
; CHECK: call void @produce(ptr sret(%A) %out)
; CHECK-NEXT: %field = getelementptr
; ROOT-LABEL: define ptr addrspace(1) @forward_local(
; ROOT: @llvm.cj.gc.statepoint{{.*}}@produce{{.*}}ptr sret(%A) %out) [ "struct-live"(ptr %out) ]
define ptr addrspace(1) @forward_local() gc "cangjie" {
  %out = alloca %B, align 8
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  %field = getelementptr i8, ptr %out, i64 16
  %val = load ptr addrspace(1), ptr %field, align 8
  ret ptr addrspace(1) %val
}

; CHECK-LABEL: define void @wrong_offsets(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @wrong_offsets() gc "cangjie" {
  %out = alloca %Moved, align 8
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  ret void
}

; CHECK-LABEL: define void @prefix(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @prefix() gc "cangjie" {
  %out = alloca %B, align 8
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 16, i1 false)
  ret void
}

; CHECK-LABEL: define void @under_aligned(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @under_aligned() gc "cangjie" {
  %out = alloca %B, align 4
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  ret void
}

; CHECK-LABEL: define void @counted(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @counted() gc "cangjie" {
  %out = alloca %B, i32 2, align 8
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  ret void
}

; CHECK-LABEL: define void @volatile_copy(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @volatile_copy() gc "cangjie" {
  %out = alloca %B, align 8
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 true)
  ret void
}

; CHECK-LABEL: define void @subobject(
; CHECK: call void @produce(ptr sret(%A) %tmp)
; CHECK-NEXT: call void @llvm.memcpy
define void @subobject() gc "cangjie" {
  %outer = alloca { %B }, align 8
  %out = getelementptr { %B }, ptr %outer, i32 0, i32 0
  %tmp = alloca %A, align 8
  call void @produce(ptr sret(%A) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 24, i1 false)
  ret void
}
