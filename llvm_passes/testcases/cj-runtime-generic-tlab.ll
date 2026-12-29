; RUN: opt -passes=cj-runtime-lowering -verify-each -S %s | FileCheck %s
; RUN: opt -passes=cj-runtime-lowering -enable-cangjie-new-array-fastpath=false -S %s | FileCheck %s --check-prefix=OFF
; RUN: opt -passes=cangjie-o2 -S %s | FileCheck %s --check-prefix=SP
target triple = "x86_64-unknown-linux-gnu"

declare ptr addrspace(1) @llvm.cj.malloc.array.generic(ptr, i64)
declare ptr addrspace(1) @llvm.cj.malloc.local.array.generic(ptr, i64)
declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare ptr addrspace(1) @CJ_MCC_NewGenericObject(ptr, i32)
declare ptr addrspace(1) @CJ_MCC_NewAndInitEnumTupleObject(ptr, ptr addrspace(1))
declare i32 @personality(...)

; OFF-LABEL: @array(
; OFF-NOT: fast_new_array
; OFF: @CJ_MCC_NewArrayGeneric(ptr %ti, i64 %len)
; SP-LABEL: @array(
; SP: @llvm.cj.gc.statepoint(i64 6, {{.*}}@CJ_MCC_NewArray, i32 3,
; SP: @llvm.cj.gc.statepoint(i64 0, {{.*}}@CJ_MCC_NewArrayGeneric,
; CHECK-LABEL: @array(
; CHECK: [[LEN:%.*]] = freeze i64 %len
; CHECK: icmp eq i8 {{.*}}, -126
; CHECK: getelementptr i8, ptr {{.*}}, i64 64
; CHECK: getelementptr i8, ptr {{.*}}, i64 12
; CHECK: select i1 {{.*}}, i32 8,
; CHECK: [[PAY:%.*]] = mul i64 [[LEN]],
; CHECK-DAG: icmp ule i64 [[LEN]], 16368
; CHECK-DAG: icmp ule i64 [[PAY]], 16368
; CHECK: [[END:%.*]] = add i64 [[PAY]], 23
; CHECK: [[SIZE:%.*]] = and i64 [[END]], -8
; CHECK: @CJ_MCC_NewArray(ptr {{.*}}, i64 [[LEN]], i64 [[SIZE]]) {{.*}}!fast_new_array
; CHECK: @CJ_MCC_NewArrayGeneric(ptr {{.*}}, i64 [[LEN]])
; CHECK-NOT: memset
; CHECK: ret ptr addrspace(1) %alloc.result
define ptr addrspace(1) @array(ptr %ti, i64 %len) gc "cangjie" {
  %r = call ptr addrspace(1) @llvm.cj.malloc.array.generic(ptr %ti, i64 %len)
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @local(
; CHECK-NOT: alloc.check
; CHECK: @CJ_MCC_NewLocalGenericArray(
; CHECK-NOT: fast_new_array
; CHECK: ret
define ptr addrspace(1) @local(ptr %ti, i64 %len) gc "cangjie" {
  %r = call ptr addrspace(1) @llvm.cj.malloc.local.array.generic(ptr %ti, i64 %len)
  ret ptr addrspace(1) %r
}

; Escaping generic boxes from the frontend already use the object fast path.
; CHECK-LABEL: @box(
; CHECK: load i32
; CHECK: add i32 {{.*}}, 15
; CHECK: and i32 {{.*}}, -8
; CHECK: @CJ_MCC_NewObject(
define ptr addrspace(1) @box(ptr %ti, i32 %size) gc "cangjie" {
  %r = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr %ti, i32 %size)
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @generic(
; CHECK: and i8 {{.*}}, 62
; CHECK: icmp ule i32 {{.*}}, 16376
; CHECK: [[BYTES:%.*]] = and i32 {{.*}}, -8
; CHECK: icmp eq i32 {{.*}}, [[BYTES]]
; CHECK: @CJ_MCC_NewObject(ptr {{.*}}, i32 [[BYTES]])
; CHECK: @CJ_MCC_NewGenericObject(
define ptr addrspace(1) @generic(ptr %ti, i32 %bytes) gc "cangjie" {
  %r = call ptr addrspace(1) @CJ_MCC_NewGenericObject(ptr %ti, i32 %bytes)
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: @tuple(
; CHECK: @llvm.cj.gcread.ref(
; CHECK: icmp ule i64
; CHECK: sub i64
; CHECK: icmp ule i64
; CHECK: invoke noalias ptr addrspace(1) @CJ_MCC_NewObject(
; CHECK-NEXT: to label %tuple.init unwind label %handler
; CHECK: @llvm.cj.gcread.ref(
; CHECK: @llvm.cj.gcwrite.ref(
; CHECK: @llvm.cj.gcwrite.generic(
; CHECK: invoke ptr addrspace(1) @CJ_MCC_NewAndInitEnumTupleObject(
; CHECK-NEXT: to label %alloc.join unwind label %handler
; CHECK: handler:
; CHECK: phi ptr [ %ti, %alloc.slow ], [ %ti, %alloc.check
define ptr addrspace(1) @tuple(ptr %ti, ptr addrspace(1) %args) gc "cangjie" personality ptr @personality {
entry:
  %r = invoke ptr addrspace(1) @CJ_MCC_NewAndInitEnumTupleObject(ptr %ti, ptr addrspace(1) %args)
      to label %ok unwind label %handler
ok:
  %value = phi ptr addrspace(1) [ %r, %entry ]
  ret ptr addrspace(1) %value
handler:
  %type = phi ptr [ %ti, %entry ]
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}
