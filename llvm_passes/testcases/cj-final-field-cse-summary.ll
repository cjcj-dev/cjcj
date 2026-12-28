; RUN: opt -aa-pipeline=basic-aa,cj-alias-analysis -passes='function(cj-final-field-cse),verify' -S %s | FileCheck %s

target triple = "x86_64-unknown-linux-gnu"
declare void @ordinary()
declare void @init(ptr addrspace(1))

; Two loads share the backward walk. The backedge reenters the current
; block, so even the store after %again must block reuse of %old.
; CHECK-LABEL: @backedge(
; CHECK: %old = load i64
; CHECK: %stable = load i64
; CHECK: loop:
; CHECK: %again = load i64
; CHECK-NOT: load i64
; CHECK: %ref = load ptr addrspace(1)
; CHECK: store i64 %stable, ptr addrspace(1) %p
define i64 @backedge(ptr addrspace(1) %p, ptr addrspace(1) noalias %q,
                     ptr addrspace(1) %r, i1 %c) {
entry:
  %old = load i64, ptr addrspace(1) %p, !cj.final !0
  %stable = load i64, ptr addrspace(1) %q, !cj.final !0
  br label %loop
loop:
  %again = load i64, ptr addrspace(1) %p, !cj.final !0
  %same = load i64, ptr addrspace(1) %q, !cj.final !0
  %ref = load ptr addrspace(1), ptr addrspace(1) %r, !cj.final !0
  store i64 %same, ptr addrspace(1) %p
  br i1 %c, label %loop, label %exit
exit:
  ret i64 %again
}

; The constructor aliases only %p. The call before %late can unwind.
; CHECK-LABEL: @constructor(
; CHECK: entry:
; CHECK-NEXT: %safe = load i64
; CHECK-NEXT: br label %loop
; CHECK: loop:
; CHECK-NEXT: %changed = load i64
; CHECK-NEXT: call void @ordinary()
; CHECK-NEXT: %late = load i64
define void @constructor(ptr addrspace(1) %p, ptr addrspace(1) noalias %q,
                         ptr addrspace(1) noalias %r, i1 %c) {
entry:
  br label %loop
loop:
  %changed = load i64, ptr addrspace(1) %p, !cj.final !0
  %safe = load i64, ptr addrspace(1) %q, !cj.final !0
  call void @ordinary()
  %late = load i64, ptr addrspace(1) %r, !cj.final !0
  call void @init(ptr addrspace(1) %p)
  br i1 %c, label %loop, label %exit
exit:
  ret void
}

; Check both endpoints of the same cached path with different load positions.
; CHECK-LABEL: @endpoints(
; CHECK: merge:
; CHECK-NEXT: %b2 = load i64
; CHECK-NEXT: store i64 %b2
; CHECK-NEXT: %c2 = load i64
; CHECK-NEXT: ret i64 %a1
define i64 @endpoints(ptr addrspace(1) noalias %a, ptr addrspace(1) noalias %b,
                      ptr addrspace(1) noalias %c) {
entry:
  %b1 = load i64, ptr addrspace(1) %b, !cj.final !0
  store i64 1, ptr addrspace(1) %b
  store i64 2, ptr addrspace(1) %a
  %a1 = load i64, ptr addrspace(1) %a, !cj.final !0
  %c1 = load i64, ptr addrspace(1) %c, !cj.final !0
  br label %merge
merge:
  %a2 = load i64, ptr addrspace(1) %a, !cj.final !0
  %b2 = load i64, ptr addrspace(1) %b, !cj.final !0
  store i64 %b2, ptr addrspace(1) %c
  %c2 = load i64, ptr addrspace(1) %c, !cj.final !0
  ret i64 %a2
}

!0 = !{}
