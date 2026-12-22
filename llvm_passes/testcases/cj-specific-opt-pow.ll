; RUN: opt -passes=cj-specific-opt -S %s | FileCheck %s
; A fractional exponent needs the runtime guard unless the floating-point
; base is known never to compare less than zero.
target triple = "x86_64-unknown-linux-gnu"

declare double @llvm.pow.f64(double, double)
declare float @llvm.pow.f32(float, float)
declare float @llvm.fabs.f32(float)

define double @gamma(double %x) gc "cangjie" {
; CHECK-LABEL: define double @gamma(
; CHECK: call double @CJ_CORE_CPow(double %x, double 2.400000e+00)
  %v = call double @llvm.pow.f64(double %x, double 2.4)
  ret double %v
}

define float @magnitude(float %x) gc "cangjie" {
; CHECK-LABEL: define float @magnitude(
; CHECK: call float @powf(float %abs, float 1.500000e+00)
  %abs = call float @llvm.fabs.f32(float %x)
  %v = call float @llvm.pow.f32(float %abs, float 1.5)
  ret float %v
}
