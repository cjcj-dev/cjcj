; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; On 32-bit wasm32, a String field ({ ptr, i32, i32 }, align 4) sits at byte
; offset 4 inside an align-8 ArenaMethodKey stack alloca. Lowering
; llvm.cj.gcwrite.struct with a hardcoded align 8 contradicts the 4-mod-8
; alignment of %dst, allowing SelectionDAG to treat the copy as NoAlias with
; prior zeroinitializer stores and drop the copied field.
target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-unknown"

%String = type { ptr addrspace(1), i32, i32 }
%ArenaMethodKey = type { i32, %String, i1, i64, i64 }

declare void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1), ptr addrspace(1), ptr, i32)

define void @init_method_key(ptr noalias readonly %name) gc "cangjie" {
; CHECK-LABEL: @init_method_key(
; CHECK-NOT: llvm.cj.gcwrite.struct
; CHECK-NOT: ptr addrspace(1) align 8
; CHECK-NOT: ptr align 8
; CHECK: call void @llvm.memcpy.p1.p0.i32(ptr addrspace(1) align 4 %field, ptr align 1 %name, i32 12, i1 false)
  %key = alloca %ArenaMethodKey, align 8
  %key.as1 = addrspacecast ptr %key to ptr addrspace(1)
  %field = getelementptr inbounds nuw %ArenaMethodKey, ptr addrspace(1) %key.as1, i32 0, i32 1
  call void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1) null, ptr addrspace(1) %field, ptr %name, i32 12)
  ret void
}
