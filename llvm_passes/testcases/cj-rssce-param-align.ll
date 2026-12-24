; RUN: opt -passes=cj-rssce -S < %s | FileCheck %s

; The alignment of a parameter, on the call or on the callee, is a promise about
; the pointer. A replacement that does not keep it is undefined behaviour.

%S = type { i64, i64 }
%Packed = type <{ i8, i64, i64 }>
%Wide = type { i64, i64, i64 }

declare i64 @reads(ptr captures(none)) nounwind willreturn memory(read)
declare i64 @reads_align8(ptr align 8 captures(none)) nounwind willreturn memory(read)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

; CHECK-LABEL: define i64 @source_callee(
; CHECK: call i64 @reads_align8(ptr %tmp)
define i64 @source_callee() gc "cangjie" {
  %buf = alloca [17 x i8], align 1
  %tmp = alloca %S, align 8
  %src = getelementptr inbounds i8, ptr %buf, i64 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %tmp, ptr align 1 %src, i64 16, i1 false)
  %r = call i64 @reads_align8(ptr %tmp)
  ret i64 %r
}

; CHECK-LABEL: define i64 @source_call_site(
; CHECK: call i64 @reads(ptr align 8 %tmp)
define i64 @source_call_site() gc "cangjie" {
  %buf = alloca [17 x i8], align 1
  %tmp = alloca %S, align 8
  %src = getelementptr inbounds i8, ptr %buf, i64 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %tmp, ptr align 1 %src, i64 16, i1 false)
  %r = call i64 @reads(ptr align 8 %tmp)
  ret i64 %r
}

; The base is aligned, but the offset is not.
; CHECK-LABEL: define i64 @source_offset(
; CHECK: call i64 @reads_align8(ptr %tmp)
define i64 @source_offset() gc "cangjie" {
  %buf = alloca %Wide, align 8
  %tmp = alloca %S, align 8
  %src = getelementptr inbounds i8, ptr %buf, i64 4
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %tmp, ptr align 4 %src, i64 16, i1 false)
  %r = call i64 @reads_align8(ptr %tmp)
  ret i64 %r
}

; CHECK-LABEL: define i64 @source_aligned(
; CHECK: [[SRC:%.*]] = getelementptr inbounds i8, ptr %buf, i64 8
; CHECK: call i64 @reads_align8(ptr [[SRC]])
define i64 @source_aligned() gc "cangjie" {
  %buf = alloca %Wide, align 8
  %tmp = alloca %S, align 8
  %src = getelementptr inbounds %Wide, ptr %buf, i64 0, i32 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %tmp, ptr align 8 %src, i64 16, i1 false)
  %r = call i64 @reads_align8(ptr %tmp)
  ret i64 %r
}

; CHECK-LABEL: define i64 @dest_callee(
; CHECK: call i64 @reads_align8(ptr %c2)
define i64 @dest_callee(ptr %x) gc "cangjie" {
  %c1 = alloca %Packed, align 1
  %c2 = alloca %S, align 8
  %d = getelementptr inbounds i8, ptr %c1, i64 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 1 %d, ptr %x, i64 16, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %c2, ptr %x, i64 16, i1 false)
  %r = call i64 @reads_align8(ptr %c2)
  ret i64 %r
}

; CHECK-LABEL: define i64 @dest_call_site(
; CHECK: call i64 @reads(ptr align 8 %c2)
define i64 @dest_call_site(ptr %x) gc "cangjie" {
  %c1 = alloca %Packed, align 1
  %c2 = alloca %S, align 8
  %d = getelementptr inbounds i8, ptr %c1, i64 1
  call void @llvm.memcpy.p0.p0.i64(ptr align 1 %d, ptr %x, i64 16, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %c2, ptr %x, i64 16, i1 false)
  %r = call i64 @reads(ptr align 8 %c2)
  ret i64 %r
}

; CHECK-LABEL: define i64 @dest_aligned(
; CHECK: call i64 @reads_align8(ptr %c1)
define i64 @dest_aligned(ptr %x) gc "cangjie" {
  %c1 = alloca %S, align 8
  %c2 = alloca %S, align 8
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %c1, ptr %x, i64 16, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %c2, ptr %x, i64 16, i1 false)
  %r = call i64 @reads_align8(ptr %c2)
  ret i64 %r
}
