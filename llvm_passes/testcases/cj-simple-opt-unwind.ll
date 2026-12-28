; RUN: opt -passes='function(cj-simple-opt),verify' -S %s | FileCheck %s

target triple = "x86_64-unknown-linux-gnu"
%Pair = type { i64, i64 }
declare void @produce(ptr sret(%Pair))
declare void @publish(ptr)
declare i32 @personality(...)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

; A callee may partially initialize the return value before unwinding.
; CHECK-LABEL: define i64 @observed_on_unwind(
; CHECK: invoke void @produce(ptr sret(%Pair) %tmp)
; CHECK: call void @llvm.memcpy
define i64 @observed_on_unwind() personality ptr @personality {
entry:
  %out = alloca %Pair
  %tmp = alloca %Pair
  store i64 17, ptr %out
  invoke void @produce(ptr sret(%Pair) %tmp) to label %ok unwind label %catch
ok:
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 16, i1 false)
  ret i64 1
catch:
  %ex = landingpad { ptr, i32 } cleanup
  %saved = load i64, ptr %out
  ret i64 %saved
}

; CHECK-LABEL: define void @published(
; CHECK: call void @produce(ptr sret(%Pair) %tmp)
; CHECK: call void @llvm.memcpy
define void @published() {
  %out = alloca %Pair
  %tmp = alloca %Pair
  call void @publish(ptr %out)
  call void @produce(ptr sret(%Pair) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 16, i1 false)
  ret void
}
