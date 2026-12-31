; RUN: opt -passes=cj-barrier-opt,verify -S %s | FileCheck %s

declare ptr @slot()
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i64)

define ptr addrspace(1) @unknown_slots(ptr %p, ptr %bits, ptr addrspace(1) %v) gc "cangjie" {
; CHECK-LABEL: @unknown_slots(
; CHECK: call void {{.*}}@llvm.cj.gcwrite.ref({{.*}}%a,
; CHECK: call ptr addrspace(1) @llvm.cj.gcread.ref({{.*}}%b)
; CHECK: store ptr addrspace(1) %v, ptr addrspace(1) %c
; CHECK-NOT: !cj.plain.slot
; CHECK: ret ptr addrspace(1)
  %call = call ptr @slot()
  %load = load ptr, ptr %p
  %int = load i64, ptr %bits
  %raw = inttoptr i64 %int to ptr
  %a = addrspacecast ptr %call to ptr addrspace(1)
  %b = addrspacecast ptr %load to ptr addrspace(1)
  %c = addrspacecast ptr %raw to ptr addrspace(1)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %v, ptr addrspace(1) null, ptr addrspace(1) %a, i32 1)
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %b)
  store ptr addrspace(1) %v, ptr addrspace(1) %c
  ret ptr addrspace(1) %r
}

; All incoming bases must be local. A call result invalidates the proof.
define void @origins(i1 %cond, ptr addrspace(1) %v) gc "cangjie" {
; CHECK-LABEL: @origins(
; CHECK: store ptr addrspace(1) %v, ptr addrspace(1) %local, {{.*}}!cj.plain.slot
; CHECK: store ptr addrspace(1) %v, ptr addrspace(1) %mixed
; CHECK-NOT: !cj.plain.slot
; CHECK: ret void
entry:
  %a = alloca [2 x ptr addrspace(1)]
  %b = alloca ptr addrspace(1)
  %field = getelementptr [2 x ptr addrspace(1)], ptr %a, i64 0, i64 1
  %unknown = call ptr @slot()
  br i1 %cond, label %other, label %join
other:
  br label %join
join:
  %phi = phi ptr [ %field, %entry ], [ %b, %other ]
  %sel = select i1 %cond, ptr %phi, ptr %unknown
  %local = addrspacecast ptr %phi to ptr addrspace(1)
  %mixed = addrspacecast ptr %sel to ptr addrspace(1)
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %v, ptr addrspace(1) null, ptr addrspace(1) %local, i32 1)
  store ptr addrspace(1) %v, ptr addrspace(1) %mixed
  ret void
}

; Each call must match its immediate callee's signature.
define internal ptr addrspace(1) @reader(ptr addrspace(1) %slot) gc "cangjie" {
; CHECK-LABEL: @reader(
; CHECK: load ptr addrspace(1), ptr addrspace(1) %slot, {{.*}}!cj.plain.slot
  %v = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) null, ptr addrspace(1) %slot)
  ret ptr addrspace(1) %v
}

define internal ptr addrspace(1) @forward(i32 %n, ptr addrspace(1) %slot) gc "cangjie" {
  %v = call ptr addrspace(1) @reader(ptr addrspace(1) %slot)
  ret ptr addrspace(1) %v
}

define ptr addrspace(1) @caller() gc "cangjie" {
  %a = alloca ptr addrspace(1)
  store ptr addrspace(1) null, ptr %a
  %slot = addrspacecast ptr %a to ptr addrspace(1)
  %v = call ptr addrspace(1) @forward(i32 1, ptr addrspace(1) %slot)
  ret ptr addrspace(1) %v
}

define void @vectors(ptr addrspace(1) %obj, ptr addrspace(1) %dst) gc "cangjie" {
; CHECK-LABEL: @vectors(
; CHECK: call void @llvm.cj.gcwrite.struct.p1.i64({{.*}}%s1, i64 16)
; CHECK: call void @llvm.cj.gcwrite.struct.p1.i64({{.*}}%s2, i64 16)
  %a = alloca { <2 x ptr addrspace(1)> }
  %b = alloca { [2 x <2 x ptr addrspace(1)>] }
  %s1 = addrspacecast ptr %a to ptr addrspace(1)
  %s2 = addrspacecast ptr %b to ptr addrspace(1)
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %obj, ptr addrspace(1) %dst, ptr addrspace(1) %s1, i64 16)
  call void @llvm.cj.gcwrite.struct.p1.i64(ptr addrspace(1) %obj, ptr addrspace(1) %dst, ptr addrspace(1) %s2, i64 16)
  ret void
}
