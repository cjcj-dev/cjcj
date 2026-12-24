; RUN: split-file %s %t
; RUN: opt -passes=cj-partial-escape-analysis,verify -S %t/args.ll | FileCheck %s --check-prefix=ARGS
; RUN: opt -passes=cj-partial-escape-analysis,verify -S %t/memory.ll | FileCheck %s --check-prefix=MEM
; RUN: opt -passes=cangjie-thinlto-postlink -debug-pass-manager -disable-output %t/memory.ll 2>&1 | FileCheck %s --check-prefix=ORDER
; RUN: opt -passes=cangjie-lto-postlink -debug-pass-manager -disable-output %t/memory.ll 2>&1 | FileCheck %s --check-prefix=ORDER
;
; Prelink SLP can pack references into vectors. ArgumentPromotion can then turn
; such a vector into a parameter. Postlink must unpack the vectors before escape
; analysis runs, and the analysis itself must stay safe if it sees one.

; ORDER-NOT: CJPartialEscapeAnalysisPass
; ORDER: Running pass: CJScalarizeGCPtrVectors
; ORDER: Running pass: CJPartialEscapeAnalysisPass

;--- args.ll
target triple = "x86_64-unknown-linux-gnu"

; ARGS-LABEL: define i64 @vector_arg(
; ARGS: store <2 x ptr addrspace(1)> %v, ptr addrspace(1) %this
define i64 @vector_arg(ptr addrspace(1) %this, <2 x ptr addrspace(1)> %v) gc "cangjie" {
  store <2 x ptr addrspace(1)> %v, ptr addrspace(1) %this, align 8
  ret i64 0
}

; ARGS-LABEL: define void @struct_arg(
; ARGS: store { ptr addrspace(1), i64 } %s, ptr addrspace(1) %this
define void @struct_arg(ptr addrspace(1) %this, { ptr addrspace(1), i64 } %s) gc "cangjie" {
  store { ptr addrspace(1), i64 } %s, ptr addrspace(1) %this, align 8
  ret void
}

;--- memory.ll
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"
%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.N = type { i64, ptr addrspace(1) }
@N.ti.offsets = private constant [2 x i32] [i32 0, i32 8]
@N.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 2, i32 16, ptr inttoptr (i64 -9223372036854775806 to ptr), i32 0, i8 8, i8 0, i16 -32766, ptr @N.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
%Pair = type { ptr addrspace(1), ptr addrspace(1) }

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

; %target comes from the heap through the second vector lane. Storing %node
; into it publishes %node, so %node must not become a stack object.
; MEM-LABEL: define void @store_through_second_lane(
; MEM-NOT: alloca {{.*}}%ObjLayout.N
; MEM: %node = call {{.*}}@CJ_MCC_NewObject(
; MEM: store ptr addrspace(1) %node, ptr addrspace(1) %next
define void @store_through_second_lane(ptr addrspace(1) %src) gc "cangjie" {
  %q = alloca %Pair, align 8
  %refs = load <2 x ptr addrspace(1)>, ptr addrspace(1) %src, align 8
  store <2 x ptr addrspace(1)> %refs, ptr %q, align 8
  %node = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @N.ti, i32 24)
  %q.second = getelementptr i8, ptr %q, i64 8
  %target = load ptr addrspace(1), ptr %q.second, align 8
  %next = getelementptr i8, ptr addrspace(1) %target, i64 16
  store ptr addrspace(1) %node, ptr addrspace(1) %next, align 8
  ret void
}

!0 = !{%ObjLayout.N undef}
