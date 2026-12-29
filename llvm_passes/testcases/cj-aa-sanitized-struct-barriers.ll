; RUN: opt -aa-pipeline=cj-alias-analysis,basic-aa -passes='cj-fill-metadata,function(aa-eval)' -disable-output %s 2>&1 | FileCheck %s --check-prefix=AA
; RUN: opt -aa-pipeline=cj-alias-analysis,basic-aa -passes='cj-fill-metadata,cangjie-o2' -S %s | FileCheck %s

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%S = type { ptr addrspace(1), i64 }

@g_static = global %S zeroinitializer

declare void @llvm.cj.gcwrite.struct.p1(ptr addrspace(1), ptr addrspace(1), ptr, i64)
declare void @llvm.cj.gcread.struct.p1(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.cj.gcwrite.static.struct(ptr, ptr, i64)
declare void @llvm.cj.gcread.static.struct(ptr, ptr, i64)

; Regression: sanitizeCJRuntimeEffects strips argmemonly (Attribute::Memory)
; from struct barrier intrinsics during in-process compilation. CJAliasAnalysis
; must resolve destination locations via MemoryLocation::getForArgument instead
; of MemoryLocation::getForDest (which returns std::nullopt when
; !onlyAccessesArgPointees(), aborting with "LLVM ERROR: error" or
; std::bad_optional_access).
; AA: Alias Analysis Evaluator Report
; CHECK-LABEL: define i64 @test_sanitized_struct_barriers(
; CHECK:       ret i64
define i64 @test_sanitized_struct_barriers(ptr addrspace(1) %obj, ptr addrspace(1) %r, i64 %v) gc "cangjie" {
entry:
  %tmp = alloca %S, align 8
  %out = alloca %S, align 8
  store ptr addrspace(1) %r, ptr %tmp, align 8
  %vptr = getelementptr inbounds i8, ptr %tmp, i64 8
  store i64 %v, ptr %vptr, align 8
  %field = getelementptr inbounds i8, ptr addrspace(1) %obj, i64 8
  call void @llvm.cj.gcwrite.struct.p1(ptr addrspace(1) %obj, ptr addrspace(1) %field, ptr %tmp, i64 16)
  call void @llvm.cj.gcread.struct.p1(ptr %out, ptr addrspace(1) %obj, ptr addrspace(1) %field, i64 16)
  call void @llvm.cj.gcwrite.static.struct(ptr @g_static, ptr %out, i64 16)
  call void @llvm.cj.gcread.static.struct(ptr %tmp, ptr @g_static, i64 16)
  %res_ptr = getelementptr inbounds i8, ptr %tmp, i64 8
  %res = load i64, ptr %res_ptr, align 8
  ret i64 %res
}
