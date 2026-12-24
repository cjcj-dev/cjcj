; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s

; CJ_MCC_GetMTableAndOuterTI returns the outer TypeInfo through an out-slot, so
; its declaration must not inherit the intrinsic's memory effects. Otherwise the
; slot looks unwritten and the reload folds to undef at -O2.

declare { ptr, ptr } @llvm.cj.get.mtable.func.outertype(ptr, ptr, i64)

define ptr addrspace(1) @call_iterator(ptr addrspace(1) %it, ptr %ti, ptr %itf) gc "cangjie" {
; CHECK-LABEL: @call_iterator(
; CHECK: %[[SLOT:.*]] = alloca ptr
; CHECK: call ptr @CJ_MCC_GetMTableAndOuterTI(ptr %ti, ptr %itf, i64 0, ptr %[[SLOT]])
; CHECK: %[[OUTER:.*]] = load ptr, ptr %[[SLOT]]
; CHECK: call ptr addrspace(1) %{{.*}}(ptr addrspace(1) %it, ptr %[[OUTER]])
  %pair = call { ptr, ptr } @llvm.cj.get.mtable.func.outertype(ptr %ti, ptr %itf, i64 0)
  %outer = extractvalue { ptr, ptr } %pair, 1
  %func = extractvalue { ptr, ptr } %pair, 0
  %r = call ptr addrspace(1) %func(ptr addrspace(1) %it, ptr %outer)
  ret ptr addrspace(1) %r
}

; CHECK: declare ptr @CJ_MCC_GetMTableAndOuterTI(ptr, ptr, i64, ptr) #[[A:[0-9]+]]
; CHECK: attributes #[[A]] = {
; CHECK-NOT: memory(
; CHECK-SAME: "gc-leaf-function"
