; RUN: opt -passes='cj-runtime-lowering,verify' -S < %s | FileCheck %s

; readonly is a parameter-only attribute; as a function attribute it is rejected
; by the verifier. The effect is expressed as memory(read).

declare ptr @llvm.cj.blackhole(ptr)

; CHECK-LABEL: define ptr @keep(
; CHECK: call ptr @CJ_LLVM_BlackHole(ptr %p)
define ptr @keep(ptr %p) {
  %r = call ptr @llvm.cj.blackhole(ptr %p)
  ret ptr %r
}

; CHECK: declare ptr @CJ_LLVM_BlackHole(ptr) #[[BH:[0-9]+]]
; CHECK: attributes #[[BH]] = { nounwind memory(read) "cj-runtime" "gc-leaf-function" }
