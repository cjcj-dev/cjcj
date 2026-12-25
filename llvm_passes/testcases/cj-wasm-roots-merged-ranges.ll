; RUN: opt -passes=cj-wasm-roots,verify -S %s | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/wasm32-unknown-wasip2/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/wasm32-unknown-unknown/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s
; RUN: sed 's/wasm32-unknown-wasi/x86_64-unknown-linux-gnu/' %s | opt -passes=cj-wasm-roots,verify -S | FileCheck %s --check-prefix=NATIVE

; The stack memory a frame publishes is one zeroed range: the allocas that may
; hold references become members of one alloca, each at its own alignment and at
; least at a word, which is what the collector scans.

; NATIVE-NOT: __cj_root_top
; NATIVE-NOT: wasm.root
; NATIVE: %a = alloca [5 x i8], align 1

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%Pair = type { ptr addrspace(1), i32 }

declare void @collect(ptr, ptr, ptr)
declare void @llvm.cj.gcread.struct.i64(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.lifetime.start.p0(ptr captures(none))
declare void @llvm.lifetime.end.p0(ptr captures(none))

; %a ends at 5: %b starts at the next word, 8. %b ends at 20: %c needs 32.
; The whole range, 40 bytes, is zeroed before the frame is linked.
; CHECK-LABEL: define void @members(
; CHECK: %wasm.root.range = alloca [40 x i8], align 16
; CHECK-NOT: = alloca [5 x i8]
; CHECK: store i32 1, ptr
; CHECK: call void @llvm.memset.p0.i64(ptr align 16 %wasm.root.range, i8 0, i64 40, i1 false)
; CHECK-NOT: call void @llvm.memset
; CHECK: store ptr %wasm.root.range, ptr
; CHECK: store i32 40, ptr
; CHECK: store ptr %wasm.root.frame, ptr @__cj_root_top
; CHECK-NOT: call void @llvm.lifetime
; CHECK: call void @collect(ptr %a, ptr %b, ptr %c)
; CHECK-NOT: call void @llvm.lifetime
; CHECK: ret void
define void @members() {
  %a = alloca [5 x i8], align 1
  %b = alloca { ptr addrspace(1), i32, i32 }, align 4
  %c = alloca [2 x ptr addrspace(1)], align 16
  call void @llvm.lifetime.start.p0(ptr %b)
  call void @collect(ptr %a, ptr %b, ptr %c)
  call void @llvm.lifetime.end.p0(ptr %b)
  ret void
}

; The offsets of the same members.
; CHECK-LABEL: define void @offsets(
; CHECK-DAG: %a = getelementptr inbounds i8, ptr %wasm.root.range, i32 0
; CHECK-DAG: %b = getelementptr inbounds i8, ptr %wasm.root.range, i32 8
; CHECK-DAG: %c = getelementptr inbounds i8, ptr %wasm.root.range, i32 32
; CHECK: ret void
define void @offsets() {
  %a = alloca [5 x i8], align 1
  %b = alloca { ptr addrspace(1), i32, i32 }, align 4
  %c = alloca [2 x ptr addrspace(1)], align 16
  call void @collect(ptr %a, ptr %b, ptr %c)
  ret void
}

; A scalar slot holds no reference and stays outside the range.
; CHECK-LABEL: define i32 @scalar(
; CHECK: %wasm.root.range = alloca [16 x i8], align 4
; CHECK: %n = alloca i32
; CHECK: ret i32
define i32 @scalar() {
  %a = alloca [2 x ptr addrspace(1)], align 4
  %n = alloca i32, align 4
  %b = alloca [2 x ptr addrspace(1)], align 4
  store volatile i32 7, ptr %n
  call void @collect(ptr %a, ptr %b, ptr null)
  %v = load volatile i32, ptr %n
  ret i32 %v
}

; One range is left as it is, with its lifetime.
; CHECK-LABEL: define void @single(
; CHECK-NOT: %wasm.root.range =
; CHECK: %a = alloca [2 x ptr addrspace(1)]
; CHECK: call void @llvm.lifetime.start.p0(ptr %a)
; CHECK: ret void
define void @single() {
  %a = alloca [2 x ptr addrspace(1)], align 4
  call void @llvm.lifetime.start.p0(ptr %a)
  call void @collect(ptr %a, ptr null, ptr null)
  ret void
}

; Each range is within the limit of the runtime, their sum is not.
; CHECK-LABEL: define void @too_large(
; CHECK-NOT: %wasm.root.range =
; CHECK: store i32 2, ptr
; CHECK: call void @llvm.memset.p0.i64(ptr align 4 %a, i8 0, i64 40000000, i1 false)
; CHECK: call void @llvm.memset.p0.i64(ptr align 4 %b, i8 0, i64 40000000, i1 false)
; CHECK: ret void
define void @too_large() {
  %a = alloca [10000000 x ptr addrspace(1)], align 4
  %b = alloca [10000000 x ptr addrspace(1)], align 4
  call void @collect(ptr %a, ptr %b, ptr null)
  ret void
}

; The type of %s is the only record of the layout of its copy: it stays apart.
; With an AggType the same alloca is a member.
; CHECK-LABEL: define void @copied_layout(
; CHECK: %wasm.root.range = alloca [16 x i8], align 4
; CHECK: %s = alloca %Pair
; CHECK: store i32 2, ptr
; CHECK: call void @llvm.memset.p0.i64(ptr align 4 %s, i8 0, i64 8, i1 false)
; CHECK: ret void
define void @copied_layout(ptr addrspace(1) %o) {
  %a = alloca [2 x ptr addrspace(1)], align 4
  %s = alloca %Pair, align 4
  %b = alloca [2 x ptr addrspace(1)], align 4
  call void @collect(ptr %a, ptr %b, ptr null)
  call void @llvm.cj.gcread.struct.i64(ptr %s, ptr addrspace(1) %o, ptr addrspace(1) %o, i64 8)
  ret void
}
; CHECK-LABEL: define void @explicit_layout(
; CHECK: %wasm.root.range = alloca [16 x i8], align 4
; CHECK-NOT: = alloca %Pair
; CHECK: ret void
define void @explicit_layout(ptr addrspace(1) %o) {
  %a = alloca [2 x ptr addrspace(1)], align 4
  %s = alloca %Pair, align 4
  call void @collect(ptr %a, ptr null, ptr null)
  call void @llvm.cj.gcread.struct.i64(ptr %s, ptr addrspace(1) %o, ptr addrspace(1) %o, i64 8), !AggType !0
  ret void
}

!0 = !{%Pair zeroinitializer}
