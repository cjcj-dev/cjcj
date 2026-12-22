; cj-specific-opt may mark only @plain as a GC leaf. Every other function can
; lower to a barrier or library call.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

declare { i64, i1 } @llvm.smul.with.overflow.i64(i64, i64)
declare { i128, i1 } @llvm.smul.with.overflow.i128(i128, i128)

define i64 @plain(ptr addrspace(1) %object, double %x) #0 gc "cangjie" {
  %value = load i64, ptr addrspace(1) %object, align 8
  %pair = call { i64, i1 } @llvm.smul.with.overflow.i64(i64 %value, i64 3)
  %product = extractvalue { i64, i1 } %pair, 0
  %y = fmul double %x, 2.0
  %z = fptosi double %y to i64
  %sum = add i64 %product, %z
  ret i64 %sum
}
define ptr addrspace(1) @loadRef(ptr addrspace(1) %field) #0 gc "cangjie" {
  %value = load ptr addrspace(1), ptr addrspace(1) %field, align 8
  ret ptr addrspace(1) %value
}
define void @storeRef(ptr addrspace(1) %field, ptr addrspace(1) %value) #0 gc "cangjie" {
  store ptr addrspace(1) %value, ptr addrspace(1) %field, align 8
  ret void
}
define i64 @loadRefAggregate(ptr addrspace(1) %field) #0 gc "cangjie" {
  %value = load { ptr addrspace(1), i64 }, ptr addrspace(1) %field, align 8
  %length = extractvalue { ptr addrspace(1), i64 } %value, 1
  ret i64 %length
}
define double @remainder(double %a, double %b) #0 gc "cangjie" {
  %value = frem double %a, %b
  ret double %value
}
define i64 @overflow128(i64 %a, i64 %b) #0 gc "cangjie" {
  %pair = call { i128, i1 } @llvm.smul.with.overflow.i128(i128 18446744073709551629, i128 36893488147419103249)
  %flag = extractvalue { i128, i1 } %pair, 1
  %value = select i1 %flag, i64 %a, i64 %b
  ret i64 %value
}
define double @convert128(i64 %a, i64 %b) #0 gc "cangjie" {
  %low = zext i64 %a to i128
  %wide = mul i128 %low, 18446744073709551629
  %value = sitofp i128 %wide to double
  ret double %value
}
define i64 @fromDouble128(double %x) #0 gc "cangjie" {
  %wide = fptosi double %x to i128
  %value = trunc i128 %wide to i64
  ret i64 %value
}
define double @operand128(ptr %p) #0 gc "cangjie" {
  %pair = load { i64, double }, ptr %p, align 8
  %value = extractvalue { i64, double } %pair, 1
  %big = fcmp oeq double %value, 0.0
  %picked = select i1 %big, i128 1, i128 2
  %converted = uitofp i128 %picked to double
  ret double %converted
}
define i64 @vector128(<2 x i64> %a) #0 gc "cangjie" {
  %wide = zext <2 x i64> %a to <2 x i128>
  %product = udiv <2 x i128> %wide, <i128 7, i128 9>
  %narrow = trunc <2 x i128> %product to <2 x i64>
  %value = extractelement <2 x i64> %narrow, i64 0
  ret i64 %value
}
define float @half(half %x) #0 gc "cangjie" {
  %value = fpext half %x to float
  ret float %value
}
define double @quad(double %x) #0 gc "cangjie" {
  %wide = fpext double %x to fp128
  %sum = fadd fp128 %wide, %wide
  %value = fptrunc fp128 %sum to double
  ret double %value
}
define void @largeAggregate(ptr %to, ptr %from) #0 gc "cangjie" {
  %value = load [64 x i64], ptr %from, align 8
  store [64 x i64] %value, ptr %to, align 8
  ret void
}

attributes #0 = { "cj_fast_call" }
