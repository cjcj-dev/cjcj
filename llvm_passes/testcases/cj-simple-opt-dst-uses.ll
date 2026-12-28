; RUN: opt -cj-callret-max-uses=7 -passes='function(cj-simple-opt),verify' -S %s | FileCheck %s --check-prefixes=CHECK,FIT
; RUN: opt -cj-callret-max-uses=6 -passes='function(cj-simple-opt),verify' -S %s | FileCheck %s --check-prefixes=CHECK,LIMIT

target triple = "x86_64-unknown-linux-gnu"
%Pair = type { i64, i64 }
declare void @produce(ptr sret(%Pair))
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

; Three outgoing edges from %out, two to %chosen, and two more to
; reach the return. Visit the select's users only once.
; CHECK-LABEL: define i64 @diamond(
; FIT: call void @produce(ptr sret(%Pair) %out)
; LIMIT: call void @produce(ptr sret(%Pair) %tmp)
; LIMIT-NEXT: call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp,
define i64 @diamond(i1 %which) {
  %out = alloca %Pair
  %tmp = alloca %Pair
  call void @produce(ptr sret(%Pair) %tmp)
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 16, i1 false)
  %a = getelementptr %Pair, ptr %out, i64 0, i32 0
  %b = getelementptr %Pair, ptr %out, i64 0, i32 1
  %chosen = select i1 %which, ptr %a, ptr %b
  %v = load i64, ptr %chosen
  ret i64 %v
}

; A load through a derived pointer between the call and copy must still
; block forwarding, even if the pointer itself was computed earlier.
; CHECK-LABEL: define i64 @observe_old_value(
; CHECK: call void @produce(ptr sret(%Pair) %tmp)
; CHECK-NEXT: %v = load i64, ptr %p
define i64 @observe_old_value() {
  %out = alloca %Pair
  %tmp = alloca %Pair
  %p = getelementptr %Pair, ptr %out, i64 0, i32 1
  store i64 42, ptr %p
  call void @produce(ptr sret(%Pair) %tmp)
  %v = load i64, ptr %p
  call void @llvm.memcpy.p0.p0.i64(ptr %out, ptr %tmp, i64 16, i1 false)
  ret i64 %v
}
