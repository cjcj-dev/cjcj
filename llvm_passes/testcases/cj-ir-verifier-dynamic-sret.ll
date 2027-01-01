; RUN: opt -passes=cj-ir-verifier -cj-ir-verifier-mode=report -disable-output %s 2>&1 | FileCheck %s
; RUN: env CJ_IR_VERIFIER_MODE=report not --crash opt -passes=cj-ir-verifier -cj-ir-verifier-mode=strict -disable-output %s 2>&1 | FileCheck %s --check-prefix=STRICT
; RUN: env CJ_IR_VERIFIER_MODE=report not --crash opt -passes=cangjie-o0 -cj-ir-verifier-mode=strict -disable-output %s 2>&1 | FileCheck %s --check-prefix=STRICT
; RUN: env CJ_IR_VERIFIER_MODE=report not --crash opt -passes=cangjie-lto-prelink -cj-ir-verifier-mode=strict -disable-output %s 2>&1 | FileCheck %s --check-prefix=STRICT
; STRICT: sret must describe sized storage.
; STRICT: LLVM ERROR: Broken function found, compilation aborted!
;
; Only the two invalid signatures at the end should produce diagnostics.
; CHECK: module function rule
; CHECK-NEXT: native_opaque sret must describe sized storage.
; CHECK-NEXT: managed_sized sret must use native storage.

%CJ.DynamicResult = type opaque
%record.S = type { ptr addrspace(1) }
%ArrayBase = type { i64, i64 }
%ArrayLayout.Ref = type { %ArrayBase, [0 x ptr addrspace(1)] }

declare void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1), ptr addrspace(1), ptr, i64)
declare void @llvm.cj.gcread.struct.i64(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.cj.array.copy.ref.i64(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i64)

define void @legacy(ptr addrspace(1) sret(i8) %result) gc "cangjie" {
  ret void
}

define void @write(ptr addrspace(1) sret(%CJ.DynamicResult) %result, ptr %src) gc "cangjie" {
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) null, ptr addrspace(1) %result, ptr %src, i64 8)
  ret void
}

define void @read(ptr addrspace(1) sret(%CJ.DynamicResult) %result, ptr %dst) gc "cangjie" {
  call void @llvm.cj.gcread.struct.i64(ptr %dst, ptr addrspace(1) null, ptr addrspace(1) %result, i64 8)
  ret void
}

define void @array_copy(ptr addrspace(1) sret(%CJ.DynamicResult) %result, ptr addrspace(1) %src) gc "cangjie" {
  %data = getelementptr %ArrayLayout.Ref, ptr addrspace(1) %result, i64 0, i32 1, i64 0
  call void @llvm.cj.array.copy.ref.i64(ptr addrspace(1) %result, ptr addrspace(1) %data, ptr addrspace(1) %src, ptr addrspace(1) %src, i64 8)
  ret void
}

define void @write_typed(ptr addrspace(1) sret(%CJ.DynamicResult) %result, ptr %src) gc "cangjie" {
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) null, ptr addrspace(1) %result, ptr %src, i64 8), !AggType !0
  ret void
}

define void @write_offset(ptr addrspace(1) sret(%CJ.DynamicResult) %result, ptr %src) gc "cangjie" {
  %field = getelementptr i8, ptr addrspace(1) %result, i64 8
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) null, ptr addrspace(1) %field, ptr %src, i64 8), !AggType !0
  ret void
}

define void @native_opaque(ptr sret(%CJ.DynamicResult) %result) gc "cangjie" {
  ret void
}

define void @managed_sized(ptr addrspace(1) sret(%record.S) %result) gc "cangjie" {
  ret void
}

!0 = !{%record.S undef}
