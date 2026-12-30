; RUN: not opt -passes=cj-wasm-roots,verify -S %s -o /dev/null 2>&1 | FileCheck %s

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @collect()
declare void @use_ref(ptr addrspace(1))
declare ptr addrspace(1) @alloc_obj()
declare i32 @get_raw_addr()

; Unwrapping an IntToPtrInst whose integer operand comes from a non-pointer
; CallBase/Argument must not synthesize a type-mismatched managed base PHI.
; CHECK-NOT: PHI node operands are not the same type
; CHECK: error: unsupported WASI root publication in inttoptr_non_ptr_base:
define void @inttoptr_non_ptr_base(i1 %cond) gc "cangjie" {
entry:
  br i1 %cond, label %left, label %right

left:
  %raw = call i32 @get_raw_addr()
  %ap = inttoptr i32 %raw to ptr addrspace(1)
  br label %join

right:
  %b = call ptr addrspace(1) @alloc_obj()
  %bp = getelementptr i8, ptr addrspace(1) %b, i32 8
  br label %join

join:
  %derived = phi ptr addrspace(1) [ %ap, %left ], [ %bp, %right ]
  call void @collect()
  call void @use_ref(ptr addrspace(1) %derived)
  ret void
}
