; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-runtime-lowering -S < %s | FileCheck %s

target triple = "x86_64-unknown-linux-gnu"
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128"

declare ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr)
declare ptr @_CN6rt_obj18rtObjGetTypeForAnyHPu(ptr)
declare ptr @_CN6rt_obj16rtObjGetTypeNameHPu(ptr)
declare i1 @_CN6rt_obj19rtObjIsInterfaceHPu(ptr)
declare i1 @_CN6rt_obj12rtObjIsClassHPu(ptr)
declare i1 @_CN6rt_obj13rtObjIsStructHPu(ptr)
declare i1 @_CN6rt_obj16rtObjIsPrimitiveHPu(ptr)
declare i1 @_CN6rt_obj14rtObjIsGenericHPu(ptr)
declare i1 @_CN6rt_obj11rtObjIsEnumHPu(ptr)
declare i1 @_CN6rt_obj15rtObjIsFunctionHPu(ptr)
declare i1 @_CN6rt_obj12rtObjIsTupleHPu(ptr)
declare i1 @_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu(ptr)
declare i1 @_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu(ptr)
declare ptr @_CN6rt_obj16rtObjGetTypeArgsHPu(ptr)
declare ptr @_CN6rt_obj21rtObjGetSuperTypeInfoHPu(ptr)
declare i32 @_CN9rt_loader25loaderGetTypeInfoModifierHPu(ptr)
declare i1 @_CN9rt_loader11loaderIsBoxHPu(ptr)
declare i64 @_CN7rt_sync18syncLiveFutureInitHm(i64)
declare i1 @_CN7rt_sync24syncLiveFutureIsCompleteHm(i64)
declare i32 @_CN7rt_sync17syncLiveMutexInitHm(i64)

; CHECK-LABEL: define ptr @obj_class
; CHECK: load i64, ptr %obj
; CHECK: and i64 {{.*}}, 281474976710655
; CHECK-NOT: call ptr @_CN6rt_obj16rtObjGetObjClassHPu
define ptr @obj_class(ptr %obj) gc "cangjie" {
  %r = call ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr %obj)
  ret ptr %r
}

; CHECK-LABEL: define ptr @type_for_any
; CHECK: and i64 {{.*}}, 281474976710655
; CHECK-NOT: call ptr @_CN6rt_obj18rtObjGetTypeForAnyHPu
define ptr @type_for_any(ptr %obj) gc "cangjie" {
  %r = call ptr @_CN6rt_obj18rtObjGetTypeForAnyHPu(ptr %obj)
  ret ptr %r
}

; CHECK-LABEL: define i1 @kind_queries
; CHECK: getelementptr i8, ptr %ti, i64 8
; CHECK: getelementptr i8, ptr %ti, i64 64
; CHECK-NOT: call i1 @_CN6rt_obj
define i1 @kind_queries(ptr %ti) gc "cangjie" {
  %a = call i1 @_CN6rt_obj19rtObjIsInterfaceHPu(ptr %ti)
  %b = call i1 @_CN6rt_obj12rtObjIsClassHPu(ptr %ti)
  %c = call i1 @_CN6rt_obj13rtObjIsStructHPu(ptr %ti)
  %d = call i1 @_CN6rt_obj16rtObjIsPrimitiveHPu(ptr %ti)
  %e = call i1 @_CN6rt_obj14rtObjIsGenericHPu(ptr %ti)
  %f = call i1 @_CN6rt_obj11rtObjIsEnumHPu(ptr %ti)
  %g = call i1 @_CN6rt_obj15rtObjIsFunctionHPu(ptr %ti)
  %h = call i1 @_CN6rt_obj12rtObjIsTupleHPu(ptr %ti)
  %i = call i1 @_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu(ptr %ti)
  %j = or i1 %a, %b
  %k = or i1 %c, %d
  %l = or i1 %e, %f
  %m = or i1 %g, %h
  %n = or i1 %i, %j
  %o = or i1 %k, %l
  %p = or i1 %m, %n
  ret i1 %p
}

; A TypeInfo-shaped buffer can be rewritten by an ABI caller.  The second
; query must observe the store rather than reuse the first kind load.
; CHECK-LABEL: define i1 @mutable_kind_query
; CHECK: load i8, ptr {{.*}}
; CHECK: store i8 -1, ptr {{.*}}
; CHECK: load i8, ptr {{.*}}
; CHECK-NOT: !invariant.load
define i1 @mutable_kind_query(ptr %ti) gc "cangjie" {
  %first = call i1 @_CN6rt_obj14rtObjIsGenericHPu(ptr %ti)
  %kind.addr = getelementptr i8, ptr %ti, i64 8
  store i8 -1, ptr %kind.addr
  %second = call i1 @_CN6rt_obj14rtObjIsGenericHPu(ptr %ti)
  ret i1 %second
}

; CHECK-LABEL: define ptr @type_fields
; CHECK: getelementptr i8, ptr {{.*}}, i64 0
; CHECK: getelementptr i8, ptr {{.*}}, i64 48
; CHECK: getelementptr i8, ptr {{.*}}, i64 64
; CHECK-NOT: call ptr @_CN6rt_obj16rtObjGetTypeNameHPu
; CHECK-NOT: call ptr @_CN6rt_obj16rtObjGetTypeArgsHPu
; CHECK-NOT: call ptr @_CN6rt_obj21rtObjGetSuperTypeInfoHPu
define ptr @type_fields(ptr %ti) gc "cangjie" {
  %a = call ptr @_CN6rt_obj16rtObjGetTypeNameHPu(ptr %ti)
  %b = call ptr @_CN6rt_obj16rtObjGetTypeArgsHPu(ptr %ti)
  %c = call ptr @_CN6rt_obj21rtObjGetSuperTypeInfoHPu(ptr %ti)
  %x = ptrtoint ptr %a to i64
  %y = ptrtoint ptr %b to i64
  %z = ptrtoint ptr %c to i64
  %s = add i64 %x, %y
  %t = add i64 %s, %z
  %r = inttoptr i64 %t to ptr
  ret ptr %r
}

; CHECK-LABEL: define i32 @modifier
; CHECK: getelementptr i8, ptr {{.*}}, i64 88
; CHECK: getelementptr i8, ptr {{.*}}, i64 8
; CHECK-NOT: call i32 @_CN9rt_loader25loaderGetTypeInfoModifierHPu
define i32 @modifier(ptr %ti) gc "cangjie" {
  %r = call i32 @_CN9rt_loader25loaderGetTypeInfoModifierHPu(ptr %ti)
  ret i32 %r
}

; CHECK-LABEL: define i1 @is_box
; CHECK-NOT: call i1 @_CN9rt_loader11loaderIsBoxHPu
define i1 @is_box(ptr %ti) gc "cangjie" {
  %r = call i1 @_CN9rt_loader11loaderIsBoxHPu(ptr %ti)
  ret i1 %r
}

; CHECK-LABEL: define i1 @is_wrapper
; CHECK: phi i64 [ {{.*}}, %{{.*}} ], [ 0, %{{.*}} ]
; CHECK: cj.runtime.wrapper.colon:
; CHECK: load i8, ptr
; CHECK-NOT: load i8, ptr
; CHECK: br i1 %{{.*}}, label %cj.runtime.wrapper.c2, label %cj.runtime.wrapper.false
; CHECK: cj.runtime.wrapper.c2:
; CHECK: load i8, ptr
; CHECK-NOT: load i8, ptr
; CHECK: br i1 %{{.*}}, label %cj.runtime.wrapper.c3, label %cj.runtime.wrapper.false
; CHECK: cj.runtime.wrapper.c3:
; CHECK: load i8, ptr
; CHECK-NOT: load i8, ptr
; CHECK: br i1 %{{.*}}, label %cj.runtime.wrapper.c4, label %cj.runtime.wrapper.false
; CHECK: cj.runtime.wrapper.c4:
; CHECK: load i8, ptr
; CHECK-NOT: call i1 @_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu
define i1 @is_wrapper(ptr %ti) gc "cangjie" {
  %r = call i1 @_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu(ptr %ti)
  ret i1 %r
}

; CHECK-LABEL: define i1 @future_complete
; CHECK: load atomic i32, ptr {{.*}} acquire
; CHECK: and i32 {{.*}}, 255
; CHECK-NOT: call i1 @_CN7rt_sync24syncLiveFutureIsCompleteHm
define i1 @future_complete(i64 %future) gc "cangjie" {
  %r = call i1 @_CN7rt_sync24syncLiveFutureIsCompleteHm(i64 %future)
  ret i1 %r
}

; CHECK-LABEL: define i64 @future_init
; CHECK: getelementptr i8, ptr %{{.*}}, i64 40
; CHECK: store i8 0, ptr %{{.*}}
; CHECK: getelementptr i8, ptr %{{.*}}, i64 44
; CHECK: store atomic i32 0, ptr %{{.*}} release
; CHECK: getelementptr i8, ptr %{{.*}}, i64 48
; CHECK: store atomic i64 0, ptr %{{.*}} release
; CHECK-NOT: call i64 @_CN7rt_sync18syncLiveFutureInitHm
define i64 @future_init(i64 %future) gc "cangjie" {
  %r = call i64 @_CN7rt_sync18syncLiveFutureInitHm(i64 %future)
  ret i64 %r
}

; CHECK-LABEL: define i32 @mutex_init
; CHECK: getelementptr i8, ptr %{{.*}}, i64 40
; CHECK: store i64 0, ptr %{{.*}}
; CHECK: getelementptr i8, ptr %{{.*}}, i64 32
; CHECK: store i8 1, ptr %{{.*}}
; CHECK: getelementptr i8, ptr %{{.*}}, i64 8
; CHECK: store i64 -1, ptr %{{.*}}
; CHECK: getelementptr i8, ptr %{{.*}}, i64 16
; CHECK: store i64 0, ptr %{{.*}}
; CHECK-NOT: call i32 @_CN7rt_sync17syncLiveMutexInitHm
define i32 @mutex_init(i64 %mutex) gc "cangjie" {
  %r = call i32 @_CN7rt_sync17syncLiveMutexInitHm(i64 %mutex)
  ret i32 %r
}

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.CangjieRuntimeABI", i32 1}
