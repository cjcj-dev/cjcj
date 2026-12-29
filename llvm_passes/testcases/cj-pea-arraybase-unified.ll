; RUN: opt -passes='cj-partial-escape-analysis,verify' -S %s | FileCheck %s
; Under Full LTO, IRMover structurally unifies %ArrayBase = type { i64 } with
; any user single-Int64-field class layout such as %"ObjLayout.default:Box".
; Dynamic-length arrays MUST stay on the heap and must never fall into the
; fixed-size non-array object stack-allocation branch.

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%"ObjLayout.default:Box" = type { i64 }
%ArrayLayout.Int64 = type { %"ObjLayout.default:Box", [0 x i64] }

@"RawArray<Int64>.ti" = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0

declare noalias ptr addrspace(1) @CJ_MCC_NewArray64(ptr, i64)

; CHECK-LABEL: define i64 @dynamic_array_unified_base(
; CHECK-NOT: alloca
; CHECK: call noalias ptr addrspace(1) @CJ_MCC_NewArray64(ptr @"RawArray<Int64>.ti", i64 %n)
define i64 @dynamic_array_unified_base(i64 %n) gc "cangjie" {
entry:
  %arr = call noalias ptr addrspace(1) @CJ_MCC_NewArray64(ptr @"RawArray<Int64>.ti", i64 %n)
  %p0 = getelementptr inbounds %ArrayLayout.Int64, ptr addrspace(1) %arr, i64 0, i32 1, i64 0
  store i64 42, ptr addrspace(1) %p0, align 8
  %v = load i64, ptr addrspace(1) %p0, align 8
  ret i64 %v
}

; CHECK-LABEL: define i64 @constant_small_array_unified_base(
; CHECK: alloca { ptr, { %"ObjLayout.default:Box", [4 x i64] } }
; CHECK-NOT: @CJ_MCC_NewArray64
define i64 @constant_small_array_unified_base() gc "cangjie" {
entry:
  %arr = call noalias ptr addrspace(1) @CJ_MCC_NewArray64(ptr @"RawArray<Int64>.ti", i64 4)
  %p0 = getelementptr inbounds %ArrayLayout.Int64, ptr addrspace(1) %arr, i64 0, i32 1, i64 0
  store i64 7, ptr addrspace(1) %p0, align 8
  %v = load i64, ptr addrspace(1) %p0, align 8
  ret i64 %v
}

!0 = !{%ArrayLayout.Int64 undef}
