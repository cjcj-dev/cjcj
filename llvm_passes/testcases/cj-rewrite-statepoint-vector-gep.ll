; RUN: split-file %s %t
; RUN: opt -passes=cj-rewrite-statepoint,verify -S %t/fixed.ll | FileCheck %s
; RUN: not opt -passes=cj-rewrite-statepoint -disable-output %t/scalable.ll 2>&1 | FileCheck %s --check-prefix=ERROR
; RUN: not opt -passes=cj-rewrite-statepoint -disable-output %t/live.ll 2>&1 | FileCheck %s --check-prefix=LIVE

; CHECK-LABEL: @fixed(
; CHECK: @llvm.cj.gc.statepoint
; CHECK: [[BASE:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate
; CHECK: insertelement <2 x ptr addrspace(1)> {{.*}}, ptr addrspace(1) [[BASE]],
; CHECK: [[SPLAT:%.*]] = shufflevector <2 x ptr addrspace(1)>
; CHECK: getelementptr i8, <2 x ptr addrspace(1)> [[SPLAT]], <2 x i64> %offsets
; ERROR: error: unsupported scalable vector GEP in scalable
; LIVE: error: unsupported scalable GC pointer vector in live

;--- fixed.ll
declare void @collect() gc "cangjie"
define <2 x ptr addrspace(1)> @fixed(ptr addrspace(1) %p, <2 x i64> %offsets) gc "cangjie" {
  call void @collect()
  %v = getelementptr i8, ptr addrspace(1) %p, <2 x i64> %offsets
  ret <2 x ptr addrspace(1)> %v
}

;--- scalable.ll
declare void @collect() gc "cangjie"
define <vscale x 2 x ptr addrspace(1)> @scalable(ptr addrspace(1) %p, <vscale x 2 x i64> %offsets) gc "cangjie" {
  call void @collect()
  %v = getelementptr i8, ptr addrspace(1) %p, <vscale x 2 x i64> %offsets
  ret <vscale x 2 x ptr addrspace(1)> %v
}

;--- live.ll
declare void @collect() gc "cangjie"
define <vscale x 2 x ptr addrspace(1)> @live(<vscale x 2 x ptr addrspace(1)> %v) gc "cangjie" {
  call void @collect()
  ret <vscale x 2 x ptr addrspace(1)> %v
}
