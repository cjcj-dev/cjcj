; RUN: split-file %s %t
; RUN: opt -mtriple=x86_64-unknown-linux-gnu -passes=cj-barrier-split,verify -S %t/native.ll | FileCheck %s --implicit-check-not="call void @llvm.cj.gcread.struct" --implicit-check-not="call void @llvm.cj.gcwrite.struct"
; RUN: opt -mtriple=aarch64-unknown-linux-gnu -passes=cj-barrier-split,verify -S %t/native.ll | FileCheck %s --implicit-check-not="call void @llvm.cj.gcread.struct" --implicit-check-not="call void @llvm.cj.gcwrite.struct"
; RUN: opt -passes=cj-barrier-split,verify -S %t/wasm.ll | FileCheck %s --check-prefix=WASM

;--- native.ll
target triple = "x86_64-unknown-linux-gnu"
%Four = type { i64, ptr addrspace(1), ptr addrspace(1), i64, [2 x ptr addrspace(1)], i64 }
%Eight = type { [8 x ptr addrspace(1)] }
%Nine = type { [9 x ptr addrspace(1)] }

declare void @llvm.cj.gcread.struct.i64(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1), ptr addrspace(1), ptr, i64)
declare void @llvm.cj.gcwrite.static.struct.i64(ptr, ptr, i64)

; Check each heap slot, plus the scalar prefix, hole and suffix.
; CHECK-LABEL: define void @copy_four(
; CHECK: call void @llvm.memcpy.p0.p1.i64({{.*}}i64 8, i1 false)
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 8
; CHECK-NEXT: {{.*}}load ptr addrspace(1), ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 16
; CHECK-NEXT: {{.*}}load ptr addrspace(1), ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 24
; CHECK-NEXT: call void @llvm.memcpy.p0.p1.i64({{.*}}i64 8, i1 false)
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 32
; CHECK-NEXT: {{.*}}load ptr addrspace(1), ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 40
; CHECK-NEXT: {{.*}}load ptr addrspace(1), ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: getelementptr inbounds i8, ptr addrspace(1) %src, i64 48
; CHECK-NEXT: call void @llvm.memcpy.p0.p1.i64({{.*}}i64 8, i1 false)
; CHECK-NEXT: call void @llvm.memcpy.p1.p0.i64({{.*}}i64 8, i1 false)
; CHECK-COUNT-2: store ptr addrspace(1) {{.*}}, ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: call void @llvm.memcpy.p1.p0.i64({{.*}}i64 8, i1 false)
; CHECK-COUNT-2: store ptr addrspace(1) {{.*}}, ptr addrspace(1) {{.*}}!cj.heap.slot
; CHECK: call void @llvm.memcpy.p1.p0.i64({{.*}}i64 8, i1 false)
; CHECK-NEXT: ret void
define void @copy_four(ptr addrspace(1) %owner, ptr addrspace(1) %src, ptr addrspace(1) %dst) gc "cangjie" {
  %tmp = alloca %Four, align 8
  call void @llvm.cj.gcread.struct.i64(ptr %tmp, ptr addrspace(1) %owner, ptr addrspace(1) %src, i64 56), !AggType !0, !cj.heap.slot !3
  call void @llvm.cj.gcwrite.struct.p0.i64(ptr addrspace(1) %owner, ptr addrspace(1) %dst, ptr %tmp, i64 56), !AggType !0, !cj.heap.slot !3
  ret void
}

; CHECK-LABEL: define void @eight(
; CHECK-COUNT-8: call void @llvm.cj.gcwrite.static.ref(
; CHECK-NEXT: ret void
define void @eight(ptr %src, ptr %dst) {
  call void @llvm.cj.gcwrite.static.struct.i64(ptr %dst, ptr %src, i64 64), !AggType !1
  ret void
}

; No partial split when the ninth reference is encountered.
; CHECK-LABEL: define void @nine(
; CHECK-NEXT: call void @llvm.cj.gcwrite.static.struct.i64(
; CHECK-NEXT: ret void
define void @nine(ptr %src, ptr %dst) {
  call void @llvm.cj.gcwrite.static.struct.i64(ptr %dst, ptr %src, i64 72), !AggType !2
  ret void
}

!0 = !{%Four undef}
!1 = !{%Eight undef}
!2 = !{%Nine undef}
!3 = !{}

;--- wasm.ll
target triple = "wasm32-unknown-wasi"
%Four = type { [4 x ptr addrspace(1)] }
declare void @llvm.cj.gcwrite.static.struct.i32(ptr, ptr, i32)

; WASM-LABEL: define void @four(
; WASM-NEXT: call void @llvm.cj.gcwrite.static.struct.i32(
; WASM-NEXT: ret void
define void @four(ptr %src, ptr %dst) {
  call void @llvm.cj.gcwrite.static.struct.i32(ptr %dst, ptr %src, i32 16), !AggType !0
  ret void
}

!0 = !{%Four undef}
