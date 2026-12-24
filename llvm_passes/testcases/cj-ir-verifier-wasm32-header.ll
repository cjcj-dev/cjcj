; RUN: opt -passes=cj-ir-verifier -cj-ir-verifier-mode=report -disable-output %s 2>&1 | FileCheck %s --implicit-check-not=box_payload

; The Wasm32 object header is 8 bytes, two pointer slots.
; @box_payload copies the whole reference-free payload @8 and is accepted.
; @untyped_payload steps over the header with a pointer stride. That stride is
; not the payload type, so it cannot prove that the payload has no references.
; CHECK: untyped_payload{{.*}}payload provenance is unknown

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Pair = type { i64, i64 }

@Pair.ti = external global %TypeInfo, !RelatedType !0

declare ptr addrspace(1) @llvm.cj.alloca.generic(ptr, i32)
declare void @llvm.memcpy.p0.p1.i64(ptr, ptr addrspace(1), i64, i1)

define void @box_payload() gc "cangjie" {
  %local = alloca %Pair, align 8
  %box = call ptr addrspace(1) @llvm.cj.alloca.generic(ptr @Pair.ti, i32 16)
  %payload = getelementptr ptr, ptr addrspace(1) %box, i32 2
  call void @llvm.memcpy.p0.p1.i64(ptr %local, ptr addrspace(1) %payload, i64 16, i1 false)
  ret void
}

define void @untyped_payload(ptr addrspace(1) %object) gc "cangjie" {
  %local = alloca ptr, align 4
  %payload = getelementptr ptr, ptr addrspace(1) %object, i32 2
  call void @llvm.memcpy.p0.p1.i64(ptr %local, ptr addrspace(1) %payload, i64 4, i1 false)
  ret void
}

!0 = !{%Pair undef}
