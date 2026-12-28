; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s --implicit-check-not=alloca
; RUN: opt -cj-spp-rematerialization-threshold=0 -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s --check-prefix=RELOC --implicit-check-not=.remat
; RUN: opt -remat-derived-at-uses=false -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s --check-prefix=POST

target triple = "x86_64-unknown-linux-gnu"
declare void @collect() gc "cangjie"

; The field exists on only one path. Recompute it once from the last
; relocated base on that path and preserve the other incoming value.
; CHECK-LABEL: @one_edge(
; CHECK: left:
; CHECK: "gc-live"(ptr addrspace(1) %obj)
; CHECK-NEXT: [[FIRST:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK-NEXT: {{.*}}"gc-live"(ptr addrspace(1) [[FIRST]])
; CHECK-NEXT: [[LAST:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK-NEXT: [[EDGE:%.*]] = getelementptr i8, ptr addrspace(1) [[LAST]], i64 8
; CHECK-NEXT: br label %join
; CHECK: %p = phi ptr addrspace(1) [ [[EDGE]], %left ], [ null, %entry ]
; RELOC-LABEL: @one_edge(
; RELOC: "gc-live"(ptr addrspace(1) %field, ptr addrspace(1) %obj)
; RELOC: @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
; RELOC: [[LAST:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token %{{.*}}, i32 1, i32 0)
; RELOC: %p = phi ptr addrspace(1) [ [[LAST]], %left ], [ null, %entry ]
; POST-LABEL: @one_edge(
; POST-COUNT-2: = getelementptr i8, ptr addrspace(1) %obj.reloc{{.*}}, i64 8
; POST-NEXT: br label %join
define ptr addrspace(1) @one_edge(ptr addrspace(1) %obj, i1 %c) gc "cangjie" {
entry:
  br i1 %c, label %left, label %join
left:
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 8
  call void @collect()
  call void @collect()
  br label %join
join:
  %p = phi ptr addrspace(1) [ %field, %left ], [ null, %entry ]
  ret ptr addrspace(1) %p
}

; Replacing all operands of the PHI with either clone would break dominance.
; CHECK-LABEL: @two_edges(
; CHECK: @llvm.cj.gc.relocate
; CHECK-NEXT: br i1
; CHECK: left:
; CHECK: [[L:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK-NEXT: [[LF:%.*]] = getelementptr i8, ptr addrspace(1) [[L]], i64 16
; CHECK-NEXT: br label %join
; CHECK: right:
; CHECK: [[R:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK-NEXT: [[RF:%.*]] = getelementptr i8, ptr addrspace(1) [[R]], i64 16
; CHECK-NEXT: br label %join
; CHECK: %p = phi ptr addrspace(1) [ [[LF]], %left ], [ [[RF]], %right ]
define ptr addrspace(1) @two_edges(ptr addrspace(1) %obj, i1 %c) gc "cangjie" {
entry:
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 16
  call void @collect()
  br i1 %c, label %left, label %right
left:
  call void @collect()
  br label %join
right:
  call void @collect()
  br label %join
join:
  %p = phi ptr addrspace(1) [ %field, %left ], [ %field, %right ]
  ret ptr addrspace(1) %p
}

; A conditional predecessor keeps the original post-statepoint policy.
; CHECK-LABEL: @conditional(
; CHECK-COUNT-2: = getelementptr i8, ptr addrspace(1) %obj.reloc{{.*}}, i64 24
; CHECK-NEXT: br i1
define ptr addrspace(1) @conditional(ptr addrspace(1) %obj, i1 %c) gc "cangjie" {
entry:
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 24
  call void @collect()
  call void @collect()
  br i1 %c, label %join, label %other
other:
  br label %join
join:
  %p = phi ptr addrspace(1) [ %field, %entry ], [ null, %other ]
  ret ptr addrspace(1) %p
}

; Use the current iteration's relocated base on the backedge.
; CHECK-LABEL: @loop(
; CHECK: header:
; CHECK: phi ptr addrspace(1) [ %obj, %entry ], [ [[BASE:%[^,]+]], %latch ]
; CHECK: %p = phi ptr addrspace(1) [ null, %entry ], [ [[BACK:%[^,]+]], %latch ]
; CHECK: latch:
; CHECK: @llvm.cj.gc.relocate
; CHECK-NEXT: {{.*}}@llvm.cj.gc.statepoint
; CHECK-NEXT: [[BASE]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK-NEXT: [[BACK]] = getelementptr i8, ptr addrspace(1) [[BASE]], i64 32
; CHECK-NEXT: br label %header
define ptr addrspace(1) @loop(ptr addrspace(1) %obj, i1 %c) gc "cangjie" {
entry:
  br label %header
header:
  %p = phi ptr addrspace(1) [ null, %entry ], [ %field, %latch ]
  br i1 %c, label %latch, label %exit
latch:
  %field = getelementptr i8, ptr addrspace(1) %obj, i64 32
  call void @collect()
  call void @collect()
  br label %header
exit:
  ret ptr addrspace(1) %p
}
