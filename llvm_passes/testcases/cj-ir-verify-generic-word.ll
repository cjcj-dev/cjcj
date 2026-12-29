; RUN: opt -passes='cj-ir-verify<pre-statepoint>,verify' -disable-output %s
; RUN: sed 's/ult i8 %%kind, 20/ult i8 %%kind, 21/' %s > %t.bad.ll
; RUN: not opt -passes='cj-ir-verify<pre-statepoint>' -disable-output %t.bad.ll 2>&1 | FileCheck %s

; The reference, primitive word and generic record paths share a field.
; Kind 20 is not a primitive, so widening the guard must fail verification.
; CHECK: invariant B {{.*}} 'store_member'
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @llvm.cj.gcwrite.generic(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.memcpy.p1.p1.i64(ptr addrspace(1), ptr addrspace(1), i64, i1)

define void @store_member(ptr addrspace(1) %obj, ptr addrspace(1) %v, i8 %kind, i32 %size) gc "cangjie" {
  %dst = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %isref = icmp slt i8 %kind, 0
  br i1 %isref, label %ref, label %value
ref:
  %other = load ptr addrspace(1), ptr addrspace(1) %dst
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %other, ptr addrspace(1) %obj, ptr addrspace(1) %dst, i32 1)
  br label %exit
value:
  %primitive = icmp ult i8 %kind, 20
  %word = icmp eq i32 %size, 8
  %nonnull = icmp ne ptr addrspace(1) %v, null
  %small = and i1 %primitive, %word
  %plain = and i1 %nonnull, %small
  br i1 %plain, label %copy, label %generic
copy:
  %payload = getelementptr i8, ptr addrspace(1) %v, i64 8
  call void @llvm.memcpy.p1.p1.i64(ptr addrspace(1) %dst, ptr addrspace(1) %payload, i64 8, i1 false)
  br label %exit
generic:
  call void @llvm.cj.gcwrite.generic(ptr addrspace(1) %obj, ptr addrspace(1) %dst, ptr addrspace(1) %v, i32 %size)
  br label %exit
exit:
  ret void
}
