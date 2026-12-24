%Root = type { ptr addrspace(1) }

declare void @consume(ptr) gc "cangjie"
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)

; CHECK-LABEL: define void @insert_zero(
; CHECK: call void @llvm.lifetime.start.p0(ptr %slot)
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 8 %slot, i8 0, i64 8, i1 false)
; CHECK-NEXT: @llvm.cj.gc.statepoint({{.*}} "struct-live"(ptr %slot)
; CHECK-NEXT: call void @llvm.lifetime.end.p0(ptr %slot)
define void @insert_zero() gc "cangjie" {
entry:
  %slot = alloca %Root, align 8
  call void @llvm.lifetime.start.p0(ptr %slot)
  call void @consume(ptr %slot)
  call void @llvm.lifetime.end.p0(ptr %slot)
  ret void
}

; A zero in another block must be moved to the start of the lifetime.
; CHECK-LABEL: define void @move_zero(
; CHECK: call void @llvm.lifetime.start.p0(ptr %slot)
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 8 %slot, i8 0, i64 8, i1 false)
; CHECK-NEXT: br label %use
; CHECK-NOT: @llvm.memset
; CHECK: @llvm.cj.gc.statepoint(
define void @move_zero() gc "cangjie" {
entry:
  %slot = alloca %Root, align 8
  call void @llvm.lifetime.start.p0(ptr %slot)
  br label %use
use:
  call void @llvm.memset.p0.i64(ptr align 8 %slot, i8 0, i64 8, i1 false)
  call void @consume(ptr %slot)
  call void @llvm.lifetime.end.p0(ptr %slot)
  ret void
}
