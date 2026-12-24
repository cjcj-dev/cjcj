%Payload = type { i64 }

declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)
declare void @llvm.memcpy.p0.p1.i64(ptr, ptr addrspace(1), i64, i1 immarg)

; Only stores in the current lifetime prove the source of a heap payload.
; CHECK: module function rule
; CHECK-NOT: fresh
; CHECK: across_start Bare memcpy/memmove payload provenance is unknown
; CHECK: across_end Bare memcpy/memmove payload provenance is unknown
define void @fresh(ptr addrspace(1) %base) gc "cangjie" {
  %spill = alloca ptr addrspace(1)
  %dst = alloca i64
  call void @llvm.lifetime.start.p0(ptr %spill)
  store ptr addrspace(1) %base, ptr %spill
  call void @llvm.lifetime.start.p0(ptr %dst)
  %reload = load ptr addrspace(1), ptr %spill
  %src = getelementptr %Payload, ptr addrspace(1) %reload, i64 0, i32 0
  call void @llvm.memcpy.p0.p1.i64(ptr %dst, ptr addrspace(1) %src, i64 8, i1 false)
  ret void
}

define void @across_start(ptr addrspace(1) %base) gc "cangjie" {
  %spill = alloca ptr addrspace(1)
  %dst = alloca i64
  store ptr addrspace(1) %base, ptr %spill
  call void @llvm.lifetime.start.p0(ptr %spill)
  %reload = load ptr addrspace(1), ptr %spill
  %src = getelementptr %Payload, ptr addrspace(1) %reload, i64 0, i32 0
  call void @llvm.memcpy.p0.p1.i64(ptr %dst, ptr addrspace(1) %src, i64 8, i1 false)
  ret void
}

define void @across_end(ptr addrspace(1) %base) gc "cangjie" {
  %spill = alloca ptr addrspace(1)
  %dst = alloca i64
  call void @llvm.lifetime.start.p0(ptr %spill)
  store ptr addrspace(1) %base, ptr %spill
  call void @llvm.lifetime.end.p0(ptr %spill)
  %reload = load ptr addrspace(1), ptr %spill
  %src = getelementptr %Payload, ptr addrspace(1) %reload, i64 0, i32 0
  call void @llvm.memcpy.p0.p1.i64(ptr %dst, ptr addrspace(1) %src, i64 8, i1 false)
  ret void
}
