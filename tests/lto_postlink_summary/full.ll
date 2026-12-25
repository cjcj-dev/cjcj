; This ThinLTO module tests membership of "shape" and dispatches through it.
; In a split-unit link, the regular LTO partition holds @vtable and exports
; both the type-id alias and the single-impl devirtualization resolution, while
; the ThinLTO partition imports both from the combined summary index.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@vtable = external constant [1 x ptr]

; EXPORT: @__typeid_shape_global_addr = hidden alias

; IMPORT-LABEL: define {{.*}}@is_shape(
; IMPORT-NOT: @llvm.type.test
; IMPORT: @__typeid_shape_global_addr
; IMPORT: ret i1
define i1 @is_shape(ptr %vt) noinline {
  %ok = call i1 @llvm.type.test(ptr %vt, metadata !"shape")
  ret i1 %ok
}

; IMPORT-LABEL: define {{.*}}@dispatch_split(
; IMPORT-NOT: call i32 %
; IMPORT: call i32 @impl(
; IMPORT-NOT: call i32 %
; IMPORT: ret i32
define i32 @dispatch_split(ptr %obj, i32 %x) noinline {
  %vt = load ptr, ptr %obj
  %ok = call i1 @llvm.type.test(ptr %vt, metadata !"shape")
  call void @llvm.assume(i1 %ok)
  %fn = load ptr, ptr %vt
  %r = call i32 %fn(ptr %obj, i32 %x)
  ret i32 %r
}

define void @_start(i32 %x) {
  %slot = alloca i1
  %obj = alloca ptr
  store ptr @vtable, ptr %obj
  %ok = call i1 @is_shape(ptr @vtable)
  store volatile i1 %ok, ptr %slot
  %r = call i32 @dispatch_split(ptr %obj, i32 %x)
  store volatile i32 %r, ptr %obj
  ret void
}

declare i1 @llvm.type.test(ptr, metadata)
declare void @llvm.assume(i1)
