; RUN: opt -passes=cj-rewrite-statepoint,verify -disable-output %s 2>&1 | FileCheck %s --implicit-check-not=sret-arg-unregistered
;
; SimplifyCFG can merge calls that write to different registered result slots.
; Only the calls with an unregistered alternative should be diagnosed.
; CHECK: sret-arg-unregistered mixed_phi produce
; CHECK-NEXT: sret-arg-unregistered mixed_select produce
; CHECK-NEXT: sret-arg-unregistered mixed_loop produce
; CHECK-NEXT: sret-arg-unregistered zero_gep produce

target triple = "x86_64-unknown-linux-gnu"
%result = type { ptr addrspace(1) }
declare void @produce(ptr noalias sret(%result)) gc "cangjie"

define void @registered(i1 %cond) gc "cangjie" {
entry:
  %a = alloca %result
  %b = alloca %result
  br i1 %cond, label %other, label %merge
other:
  br label %merge
merge:
  %p = phi ptr [ %a, %entry ], [ %b, %other ]
  %s = select i1 %cond, ptr %a, ptr %b
  call void @produce(ptr sret(%result) %p)
  call void @produce(ptr sret(%result) %s)
  ret void
}

; Follow the backedge once and check the forwarded result and the local slot.
define void @registered_loop(ptr noalias sret(%result) %a, i1 %cond, i1 %again) gc "cangjie" {
entry:
  %b = alloca %result
  %cast = addrspacecast ptr %b to ptr addrspace(2)
  %slot = addrspacecast ptr addrspace(2) %cast to ptr
  br label %loop
loop:
  %p = phi ptr [ %a, %entry ], [ %next, %loop ]
  %next = select i1 %cond, ptr %p, ptr %slot
  call void @produce(ptr sret(%result) %p)
  br i1 %again, label %loop, label %exit
exit:
  ret void
}

define void @mixed_phi(i1 %cond, ptr %unknown) gc "cangjie" {
entry:
  %a = alloca %result
  br i1 %cond, label %other, label %merge
other:
  br label %merge
merge:
  %p = phi ptr [ %a, %entry ], [ %unknown, %other ]
  call void @produce(ptr sret(%result) %p)
  ret void
}

define void @mixed_select(i1 %cond, ptr %unknown) gc "cangjie" {
  %a = alloca %result
  %s = select i1 %cond, ptr %unknown, ptr %a
  call void @produce(ptr sret(%result) %s)
  ret void
}

define void @mixed_loop(i1 %cond, i1 %again, ptr %unknown) gc "cangjie" {
entry:
  %a = alloca %result
  br label %loop
loop:
  %p = phi ptr [ %a, %entry ], [ %next, %loop ]
  %next = select i1 %cond, ptr %p, ptr %unknown
  call void @produce(ptr sret(%result) %p)
  br i1 %again, label %loop, label %exit
exit:
  ret void
}

; Even a zero-offset GEP is outside the set of admitted pointer operations.
define void @zero_gep(i1 %cond) gc "cangjie" {
  %a = alloca %result
  %b = alloca %result
  %derived = getelementptr %result, ptr %b, i64 0
  %s = select i1 %cond, ptr %a, ptr %derived
  call void @produce(ptr sret(%result) %s)
  ret void
}
