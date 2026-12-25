; This ThinLTO module tests membership of "shape". The regular LTO partition
; holds the vtable and must export its address through the summary index.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@vtable = external constant [1 x ptr]

; CHECK: @__typeid_shape_global_addr = hidden alias
define i1 @is_shape(ptr %vt) noinline {
  %ok = call i1 @llvm.type.test(ptr %vt, metadata !"shape")
  ret i1 %ok
}

define void @_start() {
  %slot = alloca i1
  %ok = call i1 @is_shape(ptr @vtable)
  store volatile i1 %ok, ptr %slot
  ret void
}

declare i1 @llvm.type.test(ptr, metadata)
