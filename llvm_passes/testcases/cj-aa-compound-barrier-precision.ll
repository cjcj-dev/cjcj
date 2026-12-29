; RUN: opt -aa-pipeline=cj-alias-analysis,basic-aa -passes='cj-fill-metadata,function(aa-eval)' -print-all-alias-modref-info -disable-output %s 2>&1 | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

%S = type { ptr addrspace(1), i64 }

declare void @llvm.cj.gcwrite.struct.p1(ptr addrspace(1), ptr addrspace(1), ptr, i64)
declare void @llvm.cj.gcread.struct.p1(ptr, ptr addrspace(1), ptr addrspace(1), i64)

; Non-static compound barriers must initialize ModRefInfo to NoModRef before
; ORing Ref/Mod, while keeping call-to-call barrier effects conservative.
; CHECK-LABEL: Function: compound_barrier_precision:
; CHECK-DAG: Just Ref:  Ptr: ptr addrspace(1)* %src	<->  call void @llvm.cj.gcwrite.struct
; CHECK-DAG: NoModRef:  Ptr: ptr addrspace(1)* %src	<->  call void @llvm.cj.gcread.struct
; CHECK-DAG: Just Mod:  Ptr: ptr addrspace(1)* %dst	<->  call void @llvm.cj.gcread.struct
; CHECK-DAG: Both ModRef:   call void @llvm.cj.gcwrite.struct{{.*}} <->   call void @llvm.cj.gcread.struct
define i64 @compound_barrier_precision(ptr addrspace(1) %obj, ptr addrspace(1) %r) gc "cangjie" {
entry:
  %src = alloca %S, align 8
  %dst = alloca %S, align 8
  store ptr addrspace(1) %r, ptr %src, align 8
  %field = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.cj.gcwrite.struct.p1(ptr addrspace(1) %obj, ptr addrspace(1) %field, ptr %src, i64 16)
  call void @llvm.cj.gcread.struct.p1(ptr %dst, ptr addrspace(1) %obj, ptr addrspace(1) %field, i64 16)
  %out_r = load ptr addrspace(1), ptr %dst, align 8
  %i = ptrtoint ptr addrspace(1) %out_r to i64
  ret i64 %i
}
