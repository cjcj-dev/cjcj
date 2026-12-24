; RUN: opt -passes=cangjie-o2 -S %s | FileCheck %s
; RUN: opt -passes=cangjie-o2 -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=PASS
; The Cangjie pipeline must run SLP vectorization exactly once.
target triple = "x86_64-unknown-linux-gnu"

; PASS: Running pass: SLPVectorizerPass on pair
; PASS-NOT: SLPVectorizerPass

define void @pair(ptr noalias %d, ptr noalias %a, ptr noalias %b) {
; CHECK-LABEL: define void @pair(
; CHECK: load <2 x i64>
; CHECK: add <2 x i64>
; CHECK: store <2 x i64>
  %a0 = load i64, ptr %a, align 8
  %b0 = load i64, ptr %b, align 8
  %s0 = add i64 %a0, %b0
  store i64 %s0, ptr %d, align 8
  %pa = getelementptr i64, ptr %a, i64 1
  %pb = getelementptr i64, ptr %b, i64 1
  %pd = getelementptr i64, ptr %d, i64 1
  %a1 = load i64, ptr %pa, align 8
  %b1 = load i64, ptr %pb, align 8
  %s1 = add i64 %a1, %b1
  store i64 %s1, ptr %pd, align 8
  ret void
}
