; RUN: opt -passes=cj-runtime-lowering -S < %s | FileCheck %s

; llvm.cj.get.vtable.func is memory(none), but CJ_MCC_UpdateVMT publishes the
; extension's function table that the following invariant loads read. Neither
; the runtime declaration nor any transitive caller may keep the effects
; inferred from the pure lookup.

declare ptr @llvm.cj.get.vtable.func(ptr, i64, i64, ptr)

; CHECK-LABEL: define ptr @lookup(
; CHECK-SAME: ) #[[PLAIN:[0-9]+]] {
; CHECK: call void @CJ_MCC_UpdateVMT(ptr %ti, ptr %itf, ptr
; CHECK: load ptr, ptr {{.*}}, !invariant.load
define ptr @lookup(ptr %ti, ptr %itf) #0 {
  %f = call ptr @llvm.cj.get.vtable.func(ptr %ti, i64 1, i64 2, ptr %itf)
  ret ptr %f
}

; CHECK-LABEL: define ptr @caller(
; CHECK-SAME: ) #[[PLAIN]] {
; CHECK: call ptr @lookup(ptr %ti, ptr %itf) #[[PLAIN]]
define ptr @caller(ptr %ti, ptr %itf) #1 {
  %f = call ptr @lookup(ptr %ti, ptr %itf) #0
  ret ptr %f
}

; CHECK: declare void @CJ_MCC_UpdateVMT(ptr, ptr, ptr) #[[VMT:[0-9]+]]

; CHECK-DAG: attributes #[[PLAIN]] = { nounwind }
; CHECK-DAG: attributes #[[VMT]] = { nounwind "cj-runtime" "gc-leaf-function" }

attributes #0 = { nounwind willreturn memory(none) }
attributes #1 = { nounwind willreturn memory(read) }
