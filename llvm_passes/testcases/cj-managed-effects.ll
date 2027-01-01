; RUN: opt -passes='cj-fill-metadata,function(early-cse<memssa>,gvn,dse,jump-threading,instcombine,loop-mssa(licm)),verify' -S %s | FileCheck %s --check-prefix=ATTR
; RUN: opt -passes='cj-runtime-lowering,function(early-cse<memssa>,gvn,instcombine),verify' -S %s | FileCheck %s --check-prefix=LOWER
; RUN: opt -passes='function(cj-string-literal-opt),verify' -S %s | FileCheck %s --check-prefix=STR

target triple = "x86_64-unknown-linux-gnu"
@.cjstring.backing = global ptr addrspace(1) null
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)
declare ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1), ptr addrspace(1))
declare void @llvm.cj.gcwrite.static.ref(ptr addrspace(1), ptr)
declare void @poll() memory(inaccessiblemem: readwrite) "gc-safepoint"

; GC can clear the slot without a visible write through either argument.
; ATTR-LABEL: @weak(
; ATTR: @llvm.cj.gcread.weakref(
; ATTR: @poll()
; ATTR: @llvm.cj.gcread.weakref(
define i1 @weak(ptr addrspace(1) %obj, ptr addrspace(1) %slot) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  call void @poll()
  %b = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}

; STR-LABEL: @mutate(
; STR: @llvm.cj.gcread.static.ref
; STR: @llvm.cj.gcwrite.static.ref
; STR: @llvm.cj.gcread.static.ref
; ATTR-LABEL: @mutate(
; ATTR: @llvm.cj.gcwrite.static.ref
; ATTR: @llvm.cj.gcread.static.ref
define i1 @mutate(ptr addrspace(1) %new) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @.cjstring.backing)
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %new, ptr @.cjstring.backing) memory(read)
  %b = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @.cjstring.backing)
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}

; Lowered barriers keep their CJ_MCC_* names until the direct-runtime pass runs.
; ATTR-LABEL: @lowered_barrier(
; ATTR: call ptr addrspace(1) @CJ_MCC_ReadRefField
; ATTR: call ptr addrspace(1) @CJ_MCC_ReadRefField
declare ptr addrspace(1) @CJ_MCC_ReadRefField(ptr addrspace(1), ptr addrspace(1)) memory(argmem: read)
define i1 @lowered_barrier(ptr addrspace(1) %obj, ptr addrspace(1) %slot) gc "cangjie" {
  %a = call ptr addrspace(1) @CJ_MCC_ReadRefField(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %b = call ptr addrspace(1) @CJ_MCC_ReadRefField(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}

; An integer address does not denote LLVM argument memory. The loader can
; update the VMT cache. Prefixes also match non-query functions.
declare i64 @_CN9rt_loader15loaderGetMTableHmm(i64, i64)
declare void @rtObjPublish(ptr)
declare i1 @CJ_MCC_IsFunction(ptr)
; ATTR-LABEL: @publish(
; ATTR: call i64 @_CN9rt_loader15loaderGetMTableHmm
; ATTR: call void @rtObjPublish
; ATTR: call i1 @CJ_MCC_IsFunction
; ATTR: store i8
; ATTR: call i1 @CJ_MCC_IsFunction
define i1 @publish(ptr noalias %ti, ptr noalias %super) gc "cangjie" {
  call i64 @_CN9rt_loader15loaderGetMTableHmm(i64 1, i64 2)
  call void @rtObjPublish(ptr %ti)
  %a = call i1 @CJ_MCC_IsFunction(ptr %ti)
  store i8 3, ptr %super
  %b = call i1 @CJ_MCC_IsFunction(ptr %ti)
  %eq = icmp eq i1 %a, %b
  ret i1 %eq
}

declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32) allockind("alloc") nounwind willreturn memory(inaccessiblemem: readwrite)
declare ptr addrspace(1) @CJ_MCC_NewArray64(ptr, i64) allocsize(1) nounwind willreturn memory(none)
declare void @CJ_MCC_ThrowArithmeticException() nounwind willreturn memory(none)
; ATTR-LABEL: @may_throw(
; ATTR: call {{.*}}@CJ_MCC_NewObject(
; ATTR: call {{.*}}@CJ_MCC_NewArray64(
; ATTR: call void @CJ_MCC_ThrowArithmeticException()
define void @may_throw(ptr %ti) gc "cangjie" {
  call ptr addrspace(1) @CJ_MCC_NewObject(ptr %ti, i32 24) allockind("alloc")
  call ptr addrspace(1) @CJ_MCC_NewArray64(ptr %ti, i64 -1) nounwind willreturn memory(none)
  call void @CJ_MCC_ThrowArithmeticException() nounwind willreturn memory(none)
  ret void
}

declare ptr @llvm.cj.get.mtable.func(ptr, ptr, i64)
declare ptr @llvm.cj.get.method.outertype(ptr, ptr, i64)
declare ptr @llvm.cj.get.type.info(ptr, i32, ptr)
declare i1 @llvm.cj.is.subtype(ptr, ptr)
declare void @reload()
; LOWER-LABEL: @lookup(
; LOWER: call ptr @CJ_MCC_GetMTable(
; LOWER: call ptr @CJ_MCC_GetMethodOuterTI(
; LOWER: call ptr @CJ_MCC_GetOrCreateTypeInfo(
; LOWER: call i1 @CJ_MCC_IsSubType(
; LOWER: call void @reload()
; LOWER: call ptr @CJ_MCC_GetMethodOuterTI(
define i1 @lookup(ptr %ti, ptr %itf) gc "cangjie" {
  %m = call ptr @llvm.cj.get.mtable.func(ptr %ti, ptr %itf, i64 0)
  %a = call ptr @llvm.cj.get.method.outertype(ptr %ti, ptr %itf, i64 0) memory(none) speculatable
  call ptr @llvm.cj.get.type.info(ptr %ti, i32 0, ptr null)
  call i1 @llvm.cj.is.subtype(ptr %ti, ptr %itf)
  call void @reload()
  %b = call ptr @llvm.cj.get.method.outertype(ptr %ti, ptr %itf, i64 0) memory(none) speculatable
  %eq = icmp eq ptr %a, %b
  ret i1 %eq
}

; Neither the read result nor aliased barrier operands are fresh allocations.
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
; ATTR-LABEL: @alias(
; ATTR: call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %p, ptr addrspace(1) %p)
define ptr addrspace(1) @alias(ptr addrspace(1) %p) gc "cangjie" {
  %r = call noalias ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) noalias %p, ptr addrspace(1) readonly %p)
  ret ptr addrspace(1) %r
}

; ATTR-LABEL: @loop(
; ATTR: body:
; ATTR: call ptr addrspace(1) @llvm.cj.gcread.weakref(
; ATTR: call void @poll()
define ptr addrspace(1) @loop(ptr addrspace(1) %obj, ptr addrspace(1) %slot, i64 %n) gc "cangjie" {
entry:
  br label %body
body:
  %i = phi i64 [ 0, %entry ], [ %next, %body ]
  %r = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  call void @poll()
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, %n
  br i1 %more, label %body, label %done
done:
  ret ptr addrspace(1) %r
}

; A deferred lookup may publish the extension's function table.
declare ptr @llvm.cj.get.vtable.func(ptr, i64, i64, ptr)
; ATTR-LABEL: @deferred(
; ATTR: call ptr @llvm.cj.get.vtable.func
define void @deferred(ptr %ti, ptr %itf) gc "cangjie" {
  call ptr @llvm.cj.get.vtable.func(ptr %ti, i64 1, i64 2, ptr %itf)
  ret void
}

; Class metadata may be shared by many objects.
declare noalias ptr @CJ_MCC_GetObjClass(ptr noalias)
; ATTR-LABEL: @shared_class(
; ATTR: call ptr @CJ_MCC_GetObjClass(ptr %obj)
define ptr @shared_class(ptr %obj) gc "cangjie" {
  %c = call noalias ptr @CJ_MCC_GetObjClass(ptr noalias %obj)
  ret ptr %c
}
