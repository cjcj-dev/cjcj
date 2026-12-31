; RUN: opt -aa-pipeline=cj-alias-analysis -passes='aa-eval,verify' -print-all-alias-modref-info -disable-output %s 2>&1 | FileCheck %s

@g = global i64 0
declare ptr addrspace(1) @new() "cj-heapmalloc"
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))

; A dominating phi can carry the allocation from the preceding iteration.
define void @carried(i1 %again, ptr addrspace(1) %init) gc "cangjie" {
; CHECK-LABEL: Function: carried:
; CHECK: MayAlias: i64 addrspace(1)* %cur, i64 addrspace(1)* %prev
entry:
  br label %loop
loop:
  %prev = phi ptr addrspace(1) [ %init, %entry ], [ %cur, %loop ]
  %v = load i64, ptr addrspace(1) %prev
  %cur = call ptr addrspace(1) @new()
  store i64 %v, ptr addrspace(1) %cur
  br i1 %again, label %loop, label %exit
exit:
  ret void
}

; An unmarked stack slot can be published through an AS1 cast.
define i64 @published(ptr %box) gc "cangjie" {
; CHECK-LABEL: Function: published:
; CHECK: MayAlias: i64 addrspace(1)* %ref, i64* %slot
  %slot = alloca i64
  %cast = addrspacecast ptr %slot to ptr addrspace(1)
  store ptr addrspace(1) %cast, ptr %box
  %ref = load ptr addrspace(1), ptr %box
  store i64 1, ptr %slot
  %v = load i64, ptr addrspace(1) %ref
  ret i64 %v
}

; NoAlias for the result does not constrain the allocator's GC effects.
define i64 @allocation() gc "cangjie" {
; CHECK-LABEL: Function: allocation:
; CHECK: NoAlias: i64 addrspace(1)* %obj, i64* @g
; CHECK: Both ModRef: Ptr: i64* @g {{.*}} @new()
  %obj = call ptr addrspace(1) @new()
  store i64 42, ptr addrspace(1) %obj
  %v = load i64, ptr @g
  ret i64 %v
}

; A chain at the lookup limit must stop without wrapping the depth budget.
define void @bounded(ptr addrspace(1) %root) gc "cangjie" {
; CHECK-LABEL: Function: bounded:
; CHECK-DAG: NoAlias: i64 addrspace(1)* %p1, i64* %slot
; CHECK-DAG: MayAlias: i64 addrspace(1)* %p6, i64* %slot
  %slot = alloca i64
  %p1 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %root)
  %p2 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %p1)
  %p3 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %p2)
  %p4 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %p3)
  %p5 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %p4)
  %p6 = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %p5)
  store i64 1, ptr %slot
  store i64 2, ptr addrspace(1) %p1
  store i64 3, ptr addrspace(1) %p6
  ret void
}
