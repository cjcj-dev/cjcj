; RUN: split-file %s %t
; RUN: opt -passes='cj-fill-metadata,cj-barrier-split,function(early-cse<memssa>,gvn),verify' -S %t/split.ll | FileCheck %s --check-prefix=SPLIT
; RUN: opt -passes='function(insert-cj-tbaa),verify' -S %t/array.ll | FileCheck %s --check-prefix=TBAA
; RUN: opt -passes=cj-ir-verifier -cj-ir-verifier-mode=report -disable-output %t/array.ll 2>&1 | FileCheck %s --check-prefix=VERIFY
; RUN: opt -passes='cj-runtime-lowering,verify' -S %t/typeinfo.ll | FileCheck %s --check-prefix=TI
; RUN: opt -passes='cj-partial-escape-analysis,verify' -S %t/pea.ll | FileCheck %s --check-prefix=PEA
; RUN: opt -passes='cj-wasm-roots,cj-wasm-lower-addrspace,verify' -S %t/wasm.ll | FileCheck %s --check-prefix=WASM
; RUN: opt -passes='function(cj-rssce),verify' -S %t/rssce.ll | FileCheck %s --check-prefix=RSSCE

;--- array.ll
; IRMover may rename both the header and the enclosing layout.
%Box = type { i64 }
%Renamed = type { %Box, [0 x i64] }
%ArrayLayout.Misleading = type { %Box, [0 x i64] }
declare void @llvm.cj.array.copy.ref.i64(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i64)

; Isomorphic views of one storage location must not produce disjoint tags.
; TBAA-LABEL: @views(
; TBAA: store i64 1, {{.*}} !tbaa [[TAG:![0-9]+]]
; TBAA: load i64, {{.*}} !tbaa [[TAG]]
define i64 @views(ptr addrspace(1) %p, i64 %i) gc "cangjie" {
  %a = getelementptr %Renamed, ptr addrspace(1) %p, i64 0, i32 1, i64 %i
  %b = getelementptr %ArrayLayout.Misleading, ptr addrspace(1) %p, i64 0, i32 1, i64 %i
  store i64 1, ptr addrspace(1) %a
  %v = load i64, ptr addrspace(1) %b
  ret i64 %v
}

; VERIFY: bad_copy Reference array copy requires addrspace(1) elements.
define void @bad_copy(ptr addrspace(1) %p, ptr addrspace(1) %q) gc "cangjie" {
  %a = getelementptr %Renamed, ptr addrspace(1) %p, i64 0, i32 1, i64 0
  call void @llvm.cj.array.copy.ref.i64(ptr addrspace(1) %p, ptr addrspace(1) %a, ptr addrspace(1) %q, ptr addrspace(1) %q, i64 8)
  ret void
}

; An unsupported array element has no TBAA class.
%ArrayLayout.Vector = type { %Box, [0 x <2 x i32>] }
; TBAA-LABEL: @unsupported(
; TBAA-NOT: !tbaa
; TBAA: ret
define <2 x i32> @unsupported(ptr addrspace(1) %p, i64 %i) gc "cangjie" {
  %a = getelementptr %ArrayLayout.Vector, ptr addrspace(1) %p, i64 0, i32 1, i64 %i
  %v = load <2 x i32>, ptr addrspace(1) %a
  ret <2 x i32> %v
}

;--- typeinfo.ll
%TypeInfo = type { i8, i8 }
@unrelated = global %TypeInfo zeroinitializer
declare i1 @llvm.cj.is.reference(ptr)
; TI-LABEL: @kind(
; TI: getelementptr { ptr, i8, {{.*}} }, ptr %ti, i32 0, i32 1
define i1 @kind(ptr %ti) gc "cangjie" {
  %r = call i1 @llvm.cj.is.reference(ptr %ti)
  ret i1 %r
}

;--- pea.ll
%TI = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ArrayLayout.Box = type { i64 }
@box = global %TI { ptr null, i8 -128, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !0
declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
; PEA-LABEL: @fixed(
; PEA: alloca { ptr, %ArrayLayout.Box }
define i64 @fixed() gc "cangjie" {
  %obj = call noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr @box, i32 16)
  %p = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store i64 5, ptr addrspace(1) %p
  %v = load i64, ptr addrspace(1) %p
  ret i64 %v
}
!0 = !{%ArrayLayout.Box undef}

%Unit = type {}
%Base = type { i64 }
%Units = type { %Base, [0 x %Unit] }
@units = global %TI zeroinitializer, !RelatedType !1
!1 = !{%Units undef}
declare noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr, i64)

; A negative count still throws when each element occupies zero bytes.
; PEA-LABEL: @negative_units(
; PEA: call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @units, i64 -1)
define i64 @negative_units() gc "cangjie" {
  %a = call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @units, i64 -1)
  %len = load i64, ptr addrspace(1) %a
  ret i64 %len
}

;--- wasm.ll
target datalayout = "e-m:e-p:32:32-i64:64-n32:64-S128-ni:1"
target triple = "wasm32-unknown-wasi"
declare void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1), ptr addrspace(1), ptr, i64)
; WASM-LABEL: @literal(
; WASM: call void @llvm.cj.gcwrite.struct.p1.i64({{.*}}), !AggType [[AGG:![0-9]+]]
; WASM: [[AGG]] = !{{.*}}{ ptr addrspace(1), i32 }
define void @literal(ptr addrspace(1) %p) gc "cangjie" {
  %a = alloca { ptr addrspace(1), i32 }
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %p, ptr addrspace(1) %p, ptr %a, i64 8)
  ret void
}

;--- rssce.ll
%TypeInfo.fake = type { i64 }
%Other = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Slot = type { ptr }
@fake = global %TypeInfo.fake zeroinitializer
@real = external global %Other #0
attributes #0 = { "CFileKlass" }
declare i64 @reads(ptr captures(none)) nounwind willreturn memory(read)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

; RSSCE-LABEL: @misleading_name(
; RSSCE: call i64 @reads(ptr %tmp)
define i64 @misleading_name() gc "cangjie" {
  %src = alloca %Slot
  %tmp = alloca %Slot
  store ptr @fake, ptr %src
  %p = load ptr, ptr %src
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %p, i64 8, i1 false)
  %r = call i64 @reads(ptr %tmp)
  ret i64 %r
}

; RSSCE-LABEL: @explicit_class(
; RSSCE: [[SRC:%.*]] = getelementptr inbounds i8, ptr %p, i64 0
; RSSCE: call i64 @reads(ptr [[SRC]])
define i64 @explicit_class() gc "cangjie" {
  %src = alloca %Slot
  %tmp = alloca %Slot
  store ptr @real, ptr %src
  %p = load ptr, ptr %src
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %p, i64 8, i1 false)
  %r = call i64 @reads(ptr %tmp)
  ret i64 %r
}

;--- split.ll
%Refs = type { ptr addrspace(1), ptr addrspace(1) }
declare void @llvm.cj.gcread.static.struct.i64(ptr, ptr, i64)
declare void @observe() memory(read)
; Splitting materializes a new intrinsic after the initial metadata pass.
; SPLIT-LABEL: @split(
; SPLIT: call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr %slot)
; SPLIT: call void @observe()
; SPLIT: call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr %slot)
define i1 @split(ptr %slot) gc "cangjie" {
  %tmp = alloca %Refs
  call void @llvm.cj.gcread.static.struct.i64(ptr %tmp, ptr %slot, i64 16), !AggType !0
  %a = load ptr addrspace(1), ptr %tmp
  call void @observe()
  call void @llvm.cj.gcread.static.struct.i64(ptr %tmp, ptr %slot, i64 16), !AggType !0
  %b = load ptr addrspace(1), ptr %tmp
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}
!0 = !{%Refs undef}
