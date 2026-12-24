; RUN: split-file %s %t
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/vla.ll 2>&1 | FileCheck %s --check-prefix=VLA
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %t/native-vector-struct.ll 2>&1 | FileCheck %s --check-prefix=VEC
; Roots that cannot be described must stop compilation, not go stale.

; VLA: LLVM ERROR: Variable-length GC pointer alloca in vla
; VEC: LLVM ERROR: GC pointer vector live across safepoint in native_vector_struct

;--- vla.ll
declare void @may_gc() gc "cangjie"
define void @vla(i32 %n) gc "cangjie" {
  %slot = alloca ptr addrspace(1), i32 %n, align 8
  call void @may_gc()
  ret void
}
;--- native-vector-struct.ll
declare void @native({ <2 x ptr addrspace(1)>, i32 })
define void @native_vector_struct({ <2 x ptr addrspace(1)>, i32 } %s) gc "cangjie" {
  call void @native({ <2 x ptr addrspace(1)>, i32 } %s)
  ret void
}
