; RUN: opt -cj-pea-max-liveness-facts=6 -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s --check-prefixes=CHECK,LIMIT
; RUN: opt -cj-pea-max-liveness-facts=8 -passes=cj-partial-escape-analysis,verify -S %s | FileCheck %s --check-prefixes=CHECK,BOTH
;
; Only the second field is published. Distinguishing the container from its
; published field needs field-sensitive PEA (stored references themselves stay
; on the heap so reloads remain valid heap roots). Each block accounts for two
; local or incoming facts. The mutually recursive functions need six and eight
; facts respectively.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }
%ObjLayout.Box = type { ptr addrspace(1), ptr addrspace(1) }

@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
@Box.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775805 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !1

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare void @publish(ptr addrspace(1))

; CHECK-LABEL: define void @small(
; CHECK: alloca { ptr, %ObjLayout.Box }
; CHECK-NOT: alloca { ptr, %ObjLayout.N }
; CHECK: %node = call {{.*}}@CJ_MCC_NewObject(
; CHECK: %other = call {{.*}}@CJ_MCC_NewObject(
; CHECK: call void @large(
define void @small(i1 %stop) gc "cangjie" {
entry:
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %box = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 24)
  %first = getelementptr i8, ptr addrspace(1) %box, i64 8
  store ptr addrspace(1) %node, ptr addrspace(1) %first, align 8
  %second = getelementptr i8, ptr addrspace(1) %box, i64 16
  %other = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  store ptr addrspace(1) %other, ptr addrspace(1) %second, align 8
  %out = load ptr addrspace(1), ptr addrspace(1) %second, align 8
  call void @publish(ptr addrspace(1) %out)
  br i1 %stop, label %exit, label %recurse

recurse:
  call void @large(i1 true)
  br label %exit

exit:
  ret void
}

; CHECK-LABEL: define void @large(
; LIMIT-NOT: alloca
; LIMIT: %node = call {{.*}}@CJ_MCC_NewObject(
; LIMIT: %box = call {{.*}}@CJ_MCC_NewObject(
; BOTH: alloca { ptr, %ObjLayout.Box }
; BOTH-NOT: alloca { ptr, %ObjLayout.N }
; BOTH: %node = call {{.*}}@CJ_MCC_NewObject(
; CHECK: %other = call {{.*}}@CJ_MCC_NewObject(
; CHECK: call void @small(
define void @large(i1 %stop) gc "cangjie" {
entry:
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %box = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 24)
  %first = getelementptr i8, ptr addrspace(1) %box, i64 8
  store ptr addrspace(1) %node, ptr addrspace(1) %first, align 8
  %second = getelementptr i8, ptr addrspace(1) %box, i64 16
  %other = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  store ptr addrspace(1) %other, ptr addrspace(1) %second, align 8
  br label %extra
extra:
  %out = load ptr addrspace(1), ptr addrspace(1) %second, align 8
  call void @publish(ptr addrspace(1) %out)
  br i1 %stop, label %exit, label %recurse

recurse:
  call void @small(i1 true)
  br label %exit

exit:
  ret void
}

!0 = !{%ObjLayout.N undef}
!1 = !{%ObjLayout.Box undef}
