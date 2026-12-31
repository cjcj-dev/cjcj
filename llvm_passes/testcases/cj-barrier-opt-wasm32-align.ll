; RUN: opt -passes=cj-barrier-opt,verify -S %s | FileCheck %s

; A wasm32 aggregate of references and i32 words is 4-byte aligned. The copy
; that replaces a barrier may promise only what its operands prove.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%String = type { ptr addrspace(1), i32, i32 }
%Key = type { i32, %String }

declare void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1), ptr addrspace(1), ptr, i32)
declare void @llvm.cj.gcread.struct.i32(ptr, ptr addrspace(1), ptr addrspace(1), i32)
declare void @llvm.cj.array.copy.struct.i32(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)

; CHECK-LABEL: @write_field(
; CHECK: call void @llvm.memcpy.p1.p0.i32(ptr addrspace(1) align 4 %dst, ptr align 1 %src, i32 12, i1 false)
define void @write_field(ptr %src) gc "cangjie" {
  %key = alloca %Key, align 8
  %name = getelementptr inbounds %Key, ptr %key, i32 0, i32 1
  %dst = addrspacecast ptr %name to ptr addrspace(1)
  call void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1) null, ptr addrspace(1) %dst, ptr %src, i32 12)
  ret void
}

; CHECK-LABEL: @read_field(
; CHECK: call void @llvm.memcpy.p0.p1.i32(ptr align 4 %out, ptr addrspace(1) align 8 %src, i32 8, i1 false)
define void @read_field() gc "cangjie" {
  %out = alloca %String, align 4
  %key = alloca %Key, align 16
  %name = getelementptr inbounds i8, ptr %key, i32 8
  %src = addrspacecast ptr %name to ptr addrspace(1)
  call void @llvm.cj.gcread.struct.i32(ptr %out, ptr addrspace(1) null, ptr addrspace(1) %src, i32 8)
  ret void
}

; CHECK-LABEL: @copy_elements(
; CHECK: call void @llvm.memmove.p1.p1.i32(ptr addrspace(1) align 4 %to.base, ptr addrspace(1) align 4 %from.1, i32 24, i1 false)
define void @copy_elements() gc "cangjie" {
  %to = alloca [4 x %String], align 4
  %from = alloca [4 x %String], align 8
  %to.base = addrspacecast ptr %to to ptr addrspace(1)
  %from.base = addrspacecast ptr %from to ptr addrspace(1)
  %from.1 = getelementptr inbounds i8, ptr addrspace(1) %from.base, i32 12
  call void @llvm.cj.array.copy.struct.i32(ptr addrspace(1) %to.base, ptr addrspace(1) %to.base, ptr addrspace(1) %from.base, ptr addrspace(1) %from.1, i32 24)
  ret void
}
