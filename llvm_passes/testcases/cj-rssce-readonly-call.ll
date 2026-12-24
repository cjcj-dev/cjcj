; RUN: opt -passes=cj-rssce -S < %s | FileCheck %s

; Copies passed to a memory(read) callee are replaced by their source. This
; needs the callee to neither write nor capture the argument.

%S = type { i64, i64 }

declare i64 @reads(ptr captures(none)) nounwind willreturn memory(read)
declare ptr @returns_arg(ptr) nounwind willreturn memory(read)
declare i64 @writes(ptr captures(none)) nounwind willreturn
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

; CHECK-LABEL: define i64 @propagate(
; CHECK: [[SRC:%.*]] = getelementptr inbounds i8, ptr %src, i64 0
; CHECK: call i64 @reads(ptr [[SRC]])
define i64 @propagate(i64 %a, i64 %b) gc "cangjie" {
  %src = alloca %S
  %tmp = alloca %S
  %f1 = getelementptr inbounds %S, ptr %src, i64 0, i32 1
  store i64 %a, ptr %src
  store i64 %b, ptr %f1
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %src, i64 16, i1 false)
  %r = call i64 @reads(ptr %tmp)
  ret i64 %r
}

; CHECK-LABEL: define i64 @captured(
; CHECK: call ptr @returns_arg(ptr %tmp)
define i64 @captured(i64 %a, i64 %b) gc "cangjie" {
  %src = alloca %S
  %tmp = alloca %S
  %f1 = getelementptr inbounds %S, ptr %src, i64 0, i32 1
  store i64 %a, ptr %src
  store i64 %b, ptr %f1
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %src, i64 16, i1 false)
  %p = call ptr @returns_arg(ptr %tmp)
  store i64 0, ptr %p
  %v = load i64, ptr %src
  ret i64 %v
}

; CHECK-LABEL: define i64 @written(
; CHECK: call i64 @writes(ptr %tmp)
define i64 @written(i64 %a, i64 %b) gc "cangjie" {
  %src = alloca %S
  %tmp = alloca %S
  %f1 = getelementptr inbounds %S, ptr %src, i64 0, i32 1
  store i64 %a, ptr %src
  store i64 %b, ptr %f1
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %src, i64 16, i1 false)
  %r = call i64 @writes(ptr %tmp)
  %v = load i64, ptr %src
  %s = add i64 %r, %v
  ret i64 %s
}
