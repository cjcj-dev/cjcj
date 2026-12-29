; RUN: opt -passes='function(cj-string-literal-opt),verify' -S %s | FileCheck %s --check-prefix=STRING
; RUN: opt -passes='cj-specific-opt<O2>,verify' -S %s | FileCheck %s --check-prefix=GEP

target triple = "x86_64-unknown-linux-gnu"
%Merged = type { ptr addrspace(1), i32, i32 }
@.cjstring.backing = global ptr addrspace(1) null
@literal = private constant %Merged { ptr addrspace(1) null, i32 1, i32 2 }
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)

; STRING-LABEL: @views(
; STRING: %a = alloca %Merged
; STRING-NOT: alloca %Merged
; STRING: %v = load ptr addrspace(1), ptr %a
define ptr addrspace(1) @views() gc "cangjie" {
  %a = alloca %Merged
  %b = alloca %Merged
  %offset = load i32, ptr getelementptr (%Merged, ptr @literal, i32 0, i32 1)
  %a1 = getelementptr %Merged, ptr %a, i32 0, i32 1
  %a2 = getelementptr %Merged, ptr %a, i32 0, i32 2
  %b1 = getelementptr %Merged, ptr %b, i32 0, i32 1
  %b2 = getelementptr %Merged, ptr %b, i32 0, i32 2
  %x = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @.cjstring.backing)
  store ptr addrspace(1) %x, ptr %a
  store i32 %offset, ptr %a1
  store i32 2, ptr %a2
  %y = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @.cjstring.backing)
  store ptr addrspace(1) %y, ptr %b
  store i32 %offset, ptr %b1
  store i32 2, ptr %b2
  %v = load ptr addrspace(1), ptr %b
  ret ptr addrspace(1) %v
}

%Header = type { i64 }
%MergedArray = type { %Header, [0 x ptr addrspace(1)] }
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))

; A legacy TBAA label must not supply a missing owner proof.
; GEP-LABEL: @different_owner(
; GEP: %hdr = getelementptr i8, ptr addrspace(1) %p, i64 8
define ptr addrspace(1) @different_owner(ptr addrspace(1) %p, ptr addrspace(1) %other, i64 %i) gc "cangjie" {
  %hdr = getelementptr i8, ptr addrspace(1) %p, i64 8
  %slot = getelementptr inbounds %MergedArray, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %i
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %other, ptr addrspace(1) %slot), !tbaa !0
  ret ptr addrspace(1) %r
}

; GEP-LABEL: @same_owner(
; GEP: %hdr = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
define ptr addrspace(1) @same_owner(ptr addrspace(1) %p, i64 %i) gc "cangjie" {
  %hdr = getelementptr i8, ptr addrspace(1) %p, i64 8
  %slot = getelementptr inbounds %MergedArray, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %i
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %p, ptr addrspace(1) %slot), !tbaa !4
  ret ptr addrspace(1) %r
}
!0 = !{!1, !2, i64 8}
!1 = !{!"ArrayLayout.R", !2, i64 8}
!2 = !{!"pointer", !3}
!3 = !{!"Simple Cangjie TBAA"}
!4 = !{!5, !2, i64 8}
!5 = !{!"cj.struct", !2, i64 8}
