; RUN: opt -passes='cj-simple-range-analysis,verify' -S %s | FileCheck %s
target triple = "x86_64-unknown-linux-gnu"

; Ordinary IEEE-754 double chains must NOT be reassociated:
; at x = 1e-20, (x + 1.0) - 1.0 rounds to 0.0, not x.
define double @ieee_rounding(double %x) gc "cangjie" {
; CHECK-LABEL: define double @ieee_rounding(
; CHECK: [[A:%.*]] = fadd double %x, 1.000000e+00
; CHECK: [[B:%.*]] = fsub double [[A]], 1.000000e+00
; CHECK: ret double [[B]]
  %a = fadd double %x, 1.0
  %b = fsub double %a, 1.0
  ret double %b
}

; At x = 2^53, (x + 1.0) + 1.0 rounds back to x twice, not x + 2.0.
define double @ieee_precision(double %x) gc "cangjie" {
; CHECK-LABEL: define double @ieee_precision(
; CHECK: [[A:%.*]] = fadd double %x, 1.000000e+00
; CHECK: [[B:%.*]] = fadd double [[A]], 1.000000e+00
; CHECK: ret double [[B]]
  %a = fadd double %x, 1.0
  %b = fadd double %a, 1.0
  ret double %b
}

; Mixed flags (only the outer op has reassoc) must NOT fold.
define double @partial_reassoc(double %x) gc "cangjie" {
; CHECK-LABEL: define double @partial_reassoc(
; CHECK: [[A:%.*]] = fadd double %x, 1.000000e+00
; CHECK: [[B:%.*]] = fadd reassoc double [[A]], 1.000000e+00
; CHECK: ret double [[B]]
  %a = fadd double %x, 1.0
  %b = fadd reassoc double %a, 1.0
  ret double %b
}

; When every participating op allows reassoc (and non-zero sum), folding is valid.
define double @full_reassoc_nonzero(double %x) gc "cangjie" {
; CHECK-LABEL: define double @full_reassoc_nonzero(
; CHECK: [[RES:%.*]] = fadd reassoc double %x, 2.000000e+00
; CHECK: ret double [[RES]]
  %a = fadd reassoc double %x, 1.0
  %b = fadd reassoc double %a, 1.0
  ret double %b
}

; Canceling to zero preserves signed-zero semantics unless nsz is also set.
define double @reassoc_zero_no_nsz(double %x) gc "cangjie" {
; CHECK-LABEL: define double @reassoc_zero_no_nsz(
; CHECK: [[A:%.*]] = fadd reassoc double %x, 1.000000e+00
; CHECK: [[B:%.*]] = fsub reassoc double [[A]], 1.000000e+00
; CHECK: ret double [[B]]
  %a = fadd reassoc double %x, 1.0
  %b = fsub reassoc double %a, 1.0
  ret double %b
}

define double @reassoc_zero_with_nsz(double %x) gc "cangjie" {
; CHECK-LABEL: define double @reassoc_zero_with_nsz(
; CHECK: [[RES:%.*]] = fadd reassoc nsz double %x, 0.000000e+00
; CHECK: ret double [[RES]]
  %a = fadd reassoc nsz double %x, 1.0
  %b = fsub reassoc nsz double %a, 1.0
  ret double %b
}
