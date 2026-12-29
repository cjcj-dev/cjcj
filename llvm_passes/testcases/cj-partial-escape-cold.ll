; RUN: opt -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s
; RUN: opt -passes='cj-partial-escape-analysis,cj-rewrite-statepoint,verify' -S %s | FileCheck %s --check-prefix=ROOT
; RUN: opt -cj-disable-partial-ea -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s --check-prefix=BASE

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }

@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @log(ptr addrspace(1), ptr addrspace(1)) cold
declare void @poll()
declare i32 @personality(...)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @llvm.cj.throw.exception(ptr addrspace(1))

; CHECK-LABEL: define i64 @report(
; CHECK-NOT: alloca
; CHECK-NOT: @CJ_MCC_NewObject
; CHECK: join:
; CHECK: [[N:%.*]] = phi i64
; CHECK-NOT: @CJ_MCC_NewObject
; CHECK: hot:
; CHECK-NEXT: ret i64 [[N]]
; CHECK: cold:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: store i64 [[N]],
; CHECK: @llvm.cj.gcwrite.ref(ptr addrspace(1) %child, ptr addrspace(1) %obj,
; CHECK: invoke void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
; BASE-LABEL: define i64 @report(
; BASE: entry:
; BASE-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; ROOT-LABEL: define i64 @report(
; ROOT: @llvm.cj.gc.statepoint{{.*}}@poll{{.*}}"gc-live"(ptr addrspace(1) %child)
; ROOT: cold:
; ROOT: @llvm.cj.gc.statepoint{{.*}}@CJ_MCC_NewObject{{.*}}"gc-live"(ptr addrspace(1) %child
define i64 @report(ptr addrspace(1) %child, i1 %change, i1 %fail) gc "cangjie" personality ptr @personality {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %val = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %ref = getelementptr i8, ptr addrspace(1) %obj, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %child, ptr addrspace(1) %obj, ptr addrspace(1) %ref, i32 1)
  br i1 %change, label %set, label %join
set:
  store i64 42, ptr addrspace(1) %val
  br label %join
join:
  call void @poll()
  br i1 %fail, label %cold, label %hot, !prof !1
hot:
  %x = load i64, ptr addrspace(1) %val
  ret i64 %x
cold:
  invoke void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
      to label %done unwind label %handler
done:
  ret i64 -1
handler:
  %exc = landingpad token cleanup
  resume token %exc
}

; CHECK-LABEL: define void @raise(
; CHECK-NOT: @CJ_MCC_NewObject
; CHECK: error:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: store i64 77,
; CHECK: call void @llvm.cj.throw.exception(ptr addrspace(1) %obj)
define void @raise(i1 %fail) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %val = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store i64 77, ptr addrspace(1) %val
  br i1 %fail, label %error, label %done
error:
  call void @llvm.cj.throw.exception(ptr addrspace(1) %obj)
  unreachable
done:
  ret void
}

; The callee may mutate the object before returning to the join.
; CHECK-LABEL: define i64 @observe(
; CHECK: entry:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: join:
; CHECK: load i64
define i64 @observe(i1 %fail) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %val = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store i64 42, ptr addrspace(1) %val
  br i1 %fail, label %cold, label %join
cold:
  call void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  br label %join
join:
  %x = load i64, ptr addrspace(1) %val
  ret i64 %x
}

; CHECK-LABEL: define i1 @identity(
; CHECK: entry:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: icmp eq ptr addrspace(1) %obj, %other
define i1 @identity(i1 %fail, ptr addrspace(1) %other) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  br i1 %fail, label %cold, label %join
cold:
  call void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  br label %join
join:
  %same = icmp eq ptr addrspace(1) %obj, %other
  ret i1 %same
}

; A handler can observe mutations made before the callee throws.
; CHECK-LABEL: define i64 @on_unwind(
; CHECK: entry:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: handler:
; CHECK: load i64
define i64 @on_unwind(i1 %fail) gc "cangjie" personality ptr @personality {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %val = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store i64 42, ptr addrspace(1) %val
  br i1 %fail, label %cold, label %done
cold:
  invoke void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
      to label %done unwind label %handler
done:
  ret i64 0
handler:
  %exc = landingpad token cleanup
  %x = load i64, ptr addrspace(1) %val
  ret i64 %x
}

; The same identity can escape repeatedly without a new allocation.
; CHECK-LABEL: define void @repeat(
; CHECK: entry:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: loop:
define void @repeat(i64 %n) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cold ]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %cold, label %done
cold:
  call void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  %next = add i64 %i, 1
  br label %loop
done:
  ret void
}

; NoKeepAlive must never turn into a strong SSA root.
; CHECK-LABEL: define void @weak(
; CHECK: entry:
; CHECK-NEXT: %obj = call {{.*}}@CJ_MCC_NewObject
; CHECK: @llvm.cj.gcwrite.ref{{.*}}i32 2)
define void @weak(ptr addrspace(1) %child, i1 %fail) gc "cangjie" {
entry:
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %ref = getelementptr i8, ptr addrspace(1) %obj, i64 16
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %child, ptr addrspace(1) %obj, ptr addrspace(1) %ref, i32 2)
  br i1 %fail, label %cold, label %done
cold:
  call void @log(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  br label %done
done:
  ret void
}

!0 = !{%ObjLayout.N undef}
!1 = !{!"branch_weights", i32 1, i32 999}
