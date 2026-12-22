; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s
; RUN: opt -passes='cj-runtime-lowering,function(early-cse<memssa>)' -S < %s | FileCheck %s --check-prefix=CSE

; These intrinsics are memory(inaccessiblemem: readwrite), but their runtime
; entry points access memory that the caller can access too, so neither the
; lowered declarations nor the retargeted calls may keep those effects.

declare ptr @llvm.cj.acquire.rawdata(ptr addrspace(1), ptr)
declare void @llvm.cj.release.rawdata(ptr addrspace(1), ptr, i32)
declare ptr @llvm.cj.get.obj.klass(ptr addrspace(1))
declare ptr @llvm.cj.get.lambda.addr(ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.fill.in.stack.trace(ptr, ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.string.dedup.canonical(ptr, ptr addrspace(1))
declare i64 @llvm.cj.create.export.handle(ptr addrspace(1))
declare ptr addrspace(1) @llvm.cj.post.throw.exception(ptr)
declare void @llvm.cj.throw.exception(ptr addrspace(1))
declare void @llvm.cj.invoke.gc(i1)

; The runtime writes *isCopy, so the stored value must not reach the return.
; CSE-LABEL: define i8 @acquire(
; CSE: call ptr @CJ_MCC_AcquireRawData(
; CSE: [[V:%.*]] = load i8, ptr %isCopy
; CSE: ret i8 [[V]]
define i8 @acquire(ptr addrspace(1) %array) gc "cangjie" {
  %isCopy = alloca i8
  store i8 1, ptr %isCopy
  %raw = call ptr @llvm.cj.acquire.rawdata(ptr addrspace(1) %array, ptr %isCopy)
  %v = load i8, ptr %isCopy
  call void @llvm.cj.release.rawdata(ptr addrspace(1) %array, ptr %raw, i32 0)
  ret i8 %v
}

; CHECK-LABEL: define void @others(
; CHECK: call ptr @CJ_MCC_GetObjClass(ptr addrspace(1) %obj){{$}}
define void @others(ptr %ti, ptr addrspace(1) %obj) gc "cangjie" {
  %k = call ptr @llvm.cj.get.obj.klass(ptr addrspace(1) %obj) memory(inaccessiblemem: readwrite)
  %l = call ptr @llvm.cj.get.lambda.addr(ptr addrspace(1) %obj)
  %s = call ptr addrspace(1) @llvm.cj.fill.in.stack.trace(ptr %ti, ptr addrspace(1) %obj)
  %d = call ptr addrspace(1) @llvm.cj.string.dedup.canonical(ptr %ti, ptr addrspace(1) %obj)
  %h = call i64 @llvm.cj.create.export.handle(ptr addrspace(1) %obj)
  %e = call ptr addrspace(1) @llvm.cj.post.throw.exception(ptr %ti)
  call void @llvm.cj.invoke.gc(i1 true)
  call void @llvm.cj.throw.exception(ptr addrspace(1) %obj)
  unreachable
}

; CHECK-DAG: declare ptr @CJ_MCC_AcquireRawData(ptr addrspace(1), ptr) #[[SAFEPOINT:[0-9]+]]
; CHECK-DAG: declare ptr addrspace(1) @CJ_MCC_FillInStackTrace(ptr, ptr addrspace(1)) #[[SAFEPOINT]]
; CHECK-DAG: declare ptr addrspace(1) @CJ_MCC_StringDedupCanonical(ptr, ptr addrspace(1)) #[[SAFEPOINT]]
; CHECK-DAG: declare i64 @CJ_MCC_CreateExportHandle(ptr addrspace(1)) #[[SAFEPOINT]]
; CHECK-DAG: declare void @CJ_MCC_ReleaseRawData(ptr addrspace(1), ptr, i32) #[[LEAF:[0-9]+]]
; CHECK-DAG: declare ptr @CJ_MCC_GetObjClass(ptr addrspace(1)) #[[LEAF]]
; CHECK-DAG: declare ptr @CJ_MCC_GetJSLambdaAddr(ptr addrspace(1)) #[[LEAF]]
; CHECK-DAG: declare ptr addrspace(1) @CJ_MCC_PostThrowException(ptr) #[[LEAF]]
; CHECK-DAG: declare void @CJ_MCC_ThrowException(ptr addrspace(1)) #[[THROW:[0-9]+]]
; CHECK-DAG: declare void @CJ_MCC_InvokeGC(i1) #[[GC:[0-9]+]]

; CHECK-DAG: attributes #[[SAFEPOINT]] = { nounwind "cj-runtime" }
; CHECK-DAG: attributes #[[LEAF]] = { nounwind "cj-runtime" "gc-leaf-function" }
; CHECK-DAG: attributes #[[THROW]] = { "cj-runtime" "gc-leaf-function" }
; Effects that are accurate are still transferred.
; CHECK-DAG: attributes #[[GC]] = { nounwind memory(inaccessiblemem: readwrite) "cj-runtime" }
