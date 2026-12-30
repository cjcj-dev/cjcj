; RUN: opt -passes=cj-generic-return-opt -verify-each -S < %s | FileCheck %s
%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%CJ.DynamicResult = type opaque
declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare void @llvm.cj.assign.generic(ptr addrspace(1), ptr addrspace(1), ptr)
declare void @llvm.cj.gcread.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @observe(ptr addrspace(1))
declare void @may_throw()
!0 = !{}

; A field getter must keep the owner and derived field together.
; CHECK-LABEL: define void @getter(
; CHECK-NOT: alloca.generic
; CHECK: @llvm.cj.gcread.generic(ptr addrspace(1) %ret, ptr addrspace(1) %base, ptr addrspace(1) %field, i32 %size)
; CHECK-NEXT: ret void
define void @getter(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %base, ptr %ti) gc "cangjie" {
  %field = getelementptr i8, ptr addrspace(1) %base, i64 24
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %box, ptr addrspace(1) %base, ptr addrspace(1) %field, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @join(
; CHECK-NOT: alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %a, ptr %ti)
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %b, ptr %ti)
; CHECK: done:
; CHECK-NEXT: ret void
define void @join(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr addrspace(1) %b, ptr %ti, i1 %cond) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  br i1 %cond, label %left, label %right
left:
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %ti)
  br label %done
right:
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %b, ptr %ti)
  br label %done
done:
  %q = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %n = load i32, ptr %q, !invariant.load !0
  %copy = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %n)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %copy, ptr addrspace(1) %box, ptr %ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %copy, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @partial(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @partial(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr addrspace(1) %a, i32 1)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @wrong_ti(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @wrong_ti(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti, ptr %other) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %other)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @intervening(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @intervening(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %ti)
  call void @may_throw()
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @escape(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @escape(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @observe(ptr addrspace(1) %box)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @alias(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @alias(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  %src = getelementptr i8, ptr addrspace(1) %ret, i64 0
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %src, ptr %ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @missing_edge(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @missing_edge(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti, i1 %cond) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  br i1 %cond, label %write, label %done
write:
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %ti)
  br label %done
done:
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; A matching read size is insufficient if it came from a different type.
; CHECK-LABEL: define void @unproven_size(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.gcread.generic(ptr addrspace(1) %box,
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @unproven_size(ptr addrspace(1) noalias sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti, ptr %other) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %other, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.gcread.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr addrspace(1) %a, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}

; CHECK-LABEL: define void @may_alias(
; CHECK: %box = call ptr addrspace(1) @llvm.cj.alloca.generic
; CHECK: @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
define void @may_alias(ptr addrspace(1) sret(%CJ.DynamicResult) %ret, ptr addrspace(1) %a, ptr %ti) gc "cangjie" {
  %p = getelementptr %TypeInfo, ptr %ti, i32 0, i32 4
  %size = load i32, ptr %p, !invariant.load !0
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %box, ptr addrspace(1) %a, ptr %ti)
  call void @llvm.cj.assign.generic(ptr addrspace(1) %ret, ptr addrspace(1) %box, ptr %ti)
  ret void
}
