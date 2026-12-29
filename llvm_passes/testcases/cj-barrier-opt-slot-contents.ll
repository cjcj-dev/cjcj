; RUN: opt -passes='cj-barrier-opt,verify' -S %s | FileCheck %s

; The address of a slot says nothing about the address stored in it.
@native = private constant { ptr, ptr addrspace(1) } zeroinitializer
@root = global ptr addrspace(1) addrspacecast (ptr @native to ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1), ptr addrspace(1))
declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @poll() "gc-safepoint"
declare void @observe() memory(read)

; CHECK-LABEL: @from_static(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret
define ptr addrspace(1) @from_static() gc "cangjie" {
  %obj = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  %field = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8, !cj.heap.slot !0
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %field), !cj.heap.slot !0
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @from_field(
; CHECK: %a = call {{.*}} !cj.heap.slot
; CHECK: %b = call {{.*}} !cj.heap.slot
; CHECK: %c = load {{.*}} !cj.heap.slot
; CHECK-NOT: !cj.heap.slot
; CHECK: ret
define ptr addrspace(1) @from_field(ptr %ti) gc "cangjie" {
  %owner = call ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 32)
  %slot = getelementptr inbounds i8, ptr addrspace(1) %owner, i64 8
  %a = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %owner, ptr addrspace(1) %slot)
  %b = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %owner, ptr addrspace(1) %slot)
  %c = load ptr addrspace(1), ptr addrspace(1) %slot
  %x = getelementptr inbounds i8, ptr addrspace(1) %a, i64 8
  %y = getelementptr inbounds i8, ptr addrspace(1) %b, i64 8
  %z = getelementptr inbounds i8, ptr addrspace(1) %c, i64 8
  %r = load ptr addrspace(1), ptr addrspace(1) %x
  store ptr addrspace(1) %r, ptr addrspace(1) %y
  %v = load ptr addrspace(1), ptr addrspace(1) %z
  ret ptr addrspace(1) %v
}

; CHECK-LABEL: @static_poll(
; CHECK: @llvm.cj.gcread.static.ref
; CHECK: @poll()
; CHECK: @llvm.cj.gcread.static.ref
; CHECK: @observe()
; CHECK: @llvm.cj.gcread.static.ref
define ptr addrspace(1) @static_poll() gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  call void @poll()
  %b = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  call void @observe()
  %c = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @root)
  ret ptr addrspace(1) %c
}
!0 = !{}

; A general heap allocator need not allocate inside the ZGC reservation.
declare ptr addrspace(1) @foreign() "cj-heapmalloc"
; CHECK-LABEL: @unknown_heap(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret
define ptr addrspace(1) @unknown_heap() gc "cangjie" {
  %a = call ptr addrspace(1) @foreign()
  %slot = getelementptr inbounds i8, ptr addrspace(1) %a, i64 8
  %v = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %a, ptr addrspace(1) %slot)
  ret ptr addrspace(1) %v
}

; An unchecked offset or freezing a poison pointer can lose provenance.
; CHECK-LABEL: @unchecked(
; CHECK-NOT: !cj.heap.slot
; CHECK: ret
define ptr addrspace(1) @unchecked(ptr %ti, i64 %off) gc "cangjie" {
  %a = call ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 32)
  %slot = getelementptr i8, ptr addrspace(1) %a, i64 %off
  %v = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %a, ptr addrspace(1) %slot)
  %candidate = getelementptr inbounds i8, ptr addrspace(1) %a, i64 %off
  %frozen = freeze ptr addrspace(1) %candidate
  %w = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %a, ptr addrspace(1) %frozen)
  ret ptr addrspace(1) %w
}
