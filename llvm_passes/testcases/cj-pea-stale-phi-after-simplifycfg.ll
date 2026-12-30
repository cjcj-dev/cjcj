; RUN: opt -passes=cj-partial-escape-analysis -S %s | FileCheck %s

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ObjLayout.Box = type { ptr addrspace(1) }

@Box.ti.offsets = private constant [1 x i32] [i32 0]
@Box.ti = global %TypeInfo { ptr null, i8 -128, i8 -63, i16 1, i32 8, ptr inttoptr (i64 -9223372036854775807 to ptr), i32 0, i8 8, i8 0, i16 -32767, ptr @Box.ti.offsets, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare i32 @__cj_personality_v0(...)

; Regression (56b22de0 #1): EA promotes both %a (invoke) and %c (in %lpad),
; recording 2 entries in RewritePhiIncoming[%p]. Promoting %a removes the unwind
; edge so simplifyCFG deletes %lpad, shrinking %p from 4 to 3 incoming values
; while leaving stale %c in RewritePhiIncoming[%p]. When PEA promotes %b (whose
; other branch would be in a separate path or loop), RewritePhiIncoming[%p].size()
; would reach 3 == getNumIncomingValues() even though %heap_arm still passes
; %heap_arg! GC read barrier on %p MUST be preserved.
; CHECK-LABEL: define ptr addrspace(1) @mixed_stack_heap_phi_after_simplifycfg(
; CHECK:       call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %p, ptr addrspace(1) %fp)
define ptr addrspace(1) @mixed_stack_heap_phi_after_simplifycfg(i32 %sel, i1 %flag, ptr addrspace(1) %heap_arg) gc "cangjie" personality ptr @__cj_personality_v0 {
entry:
  switch i32 %sel, label %heap_arm [
    i32 0, label %inv_arm
    i32 1, label %pea_arm
  ]

inv_arm:
  %a = invoke noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 16)
          to label %join unwind label %lpad

lpad:
  %lp = landingpad { ptr, i32 }
          catch ptr null
  %c = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 16)
  br label %join

pea_arm:
  %b = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @Box.ti, i32 16)
  br i1 %flag, label %join, label %ret_b

ret_b:
  ret ptr addrspace(1) %b

heap_arm:
  br label %join

join:
  %p = phi ptr addrspace(1) [ %a, %inv_arm ], [ %c, %lpad ], [ %b, %pea_arm ], [ %heap_arg, %heap_arm ]
  %fp = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  %v = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %p, ptr addrspace(1) %fp)
  ret ptr addrspace(1) %v
}

!0 = !{%ObjLayout.Box undef}
