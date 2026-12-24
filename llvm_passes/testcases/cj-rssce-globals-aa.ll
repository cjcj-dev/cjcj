; RUN: opt -passes='require<globals-aa>,function(cj-rssce)' -S < %s | FileCheck %s

; The attribute says memory(read), but GlobalsAA proves that the callee accesses
; nothing, so MemorySSA has no access for the call.

%S = type { i64, i64 }

declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

define internal i64 @zero(ptr captures(none) %p) nounwind willreturn memory(read) {
  ret i64 0
}

; CHECK-LABEL: define i64 @no_access(
; CHECK: call i64 @zero(ptr %tmp)
define i64 @no_access(i64 %a, i64 %b) gc "cangjie" {
  %src = alloca %S
  %tmp = alloca %S
  %f1 = getelementptr inbounds %S, ptr %src, i64 0, i32 1
  store i64 %a, ptr %src
  store i64 %b, ptr %f1
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %src, i64 16, i1 false)
  %r = call i64 @zero(ptr %tmp)
  ret i64 %r
}
