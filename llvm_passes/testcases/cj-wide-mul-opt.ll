; RUN: opt -passes='function(instcombine,cj-wide-mul-opt,instcombine)' -S < %s | FileCheck %s
; RUN: opt -passes=cangjie-o2 -S < %s | FileCheck %s --check-prefix=O2
; RUN: opt -passes='function(instcombine,cj-wide-mul-opt,instcombine)' -mtriple=armv7-unknown-linux-gnueabihf -S < %s | FileCheck %s --check-prefix=ARM
; RUN: opt -passes=cj-wide-mul-opt -S < %s | FileCheck %s --check-prefix=UNREACHABLE

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

; Both halves come from one multiplication.
; CHECK-LABEL: define void @wide_mul(
; CHECK-NOT: 4294967295
; CHECK: mul nuw i128
; CHECK-NOT: 4294967295
; CHECK: mul i64 %{{[ab]}}, %{{[ab]}}
; CHECK-NOT: mul
; CHECK: ret void
; O2-LABEL: define void @wide_mul(
; O2-NOT: 4294967295
; O2: mul nuw i128
; O2-NOT: 4294967295
; O2: ret void
; A 128-bit multiplication is a library call here.
; ARM-LABEL: define void @wide_mul(
; ARM-NOT: i128
; ARM: ret void
define void @wide_mul(i64 %a, i64 %b, ptr %r) {
  %al = and i64 %a, 4294967295
  %ah = lshr i64 %a, 32
  %bl = and i64 %b, 4294967295
  %bh = lshr i64 %b, 32
  %p0 = mul i64 %al, %bl
  %p1 = mul i64 %al, %bh
  %p2 = mul i64 %ah, %bl
  %p3 = mul i64 %ah, %bh
  %p0h = lshr i64 %p0, 32
  %p1l = and i64 %p1, 4294967295
  %p2l = and i64 %p2, 4294967295
  %c0 = add i64 %p0h, %p1l
  %cy = add i64 %c0, %p2l
  %p1h = lshr i64 %p1, 32
  %p2h = lshr i64 %p2, 32
  %cyh = lshr i64 %cy, 32
  %h0 = add i64 %p3, %p1h
  %h1 = add i64 %h0, %p2h
  %high = add i64 %h1, %cyh
  %s1 = shl i64 %p1, 32
  %s2 = shl i64 %p2, 32
  %l0 = add i64 %s1, %s2
  %low = add i64 %l0, %p0
  store i64 %low, ptr %r
  %r8 = getelementptr i8, ptr %r, i64 8
  store i64 %high, ptr %r8
  ret void
}

; The wrapping product of two 128-bit values, as written in Cangjie.
; CHECK-LABEL: define void @uint128_mul(
; CHECK-NOT: 4294967295
; CHECK: mul nuw i128
; CHECK-NOT: 4294967295
; CHECK: ret void
; O2-LABEL: define void @uint128_mul(
; O2-NOT: 4294967295
; O2: mul nuw i128
; O2-NOT: 4294967295
; O2: ret void
define void @uint128_mul(i64 %a, i64 %au, i64 %b, i64 %bu, ptr %r) {
  %al = and i64 %a, 4294967295
  %ah = lshr i64 %a, 32
  %bl = and i64 %b, 4294967295
  %bh = lshr i64 %b, 32
  %p0 = mul i64 %al, %bl
  %p1 = mul i64 %al, %bh
  %p2 = mul i64 %ah, %bl
  %p3 = mul i64 %ah, %bh
  %p0h = lshr i64 %p0, 32
  %p1l = and i64 %p1, 4294967295
  %p2l = and i64 %p2, 4294967295
  %c0 = add i64 %p0h, %p1l
  %cy = add i64 %c0, %p2l
  %p1h = lshr i64 %p1, 32
  %p2h = lshr i64 %p2, 32
  %cyh = lshr i64 %cy, 32
  %h0 = add i64 %p3, %p1h
  %h1 = add i64 %h0, %p2h
  %carry = add i64 %h1, %cyh
  %s1 = shl i64 %p1, 32
  %s2 = shl i64 %p2, 32
  %l0 = add i64 %s1, %s2
  %low = add i64 %l0, %p0
  %m1 = mul i64 %a, %bu
  %m2 = mul i64 %au, %b
  %t = add i64 %carry, %m1
  %high = add i64 %t, %m2
  store i64 %low, ptr %r
  %r8 = getelementptr i8, ptr %r, i64 8
  store i64 %high, ptr %r8
  ret void
}

; The partial products are needed anyway, so the low half stays an addition.
; CHECK-LABEL: define void @partial_products_used(
; CHECK-COUNT-3: mul nuw i64
; CHECK-NOT: mul
; CHECK: shl i64
; CHECK-NOT: mul
; CHECK: ret void
define void @partial_products_used(i64 %a, i64 %b, ptr %r) {
  %al = and i64 %a, 4294967295
  %ah = lshr i64 %a, 32
  %bl = and i64 %b, 4294967295
  %bh = lshr i64 %b, 32
  %p0 = mul i64 %al, %bl
  %p1 = mul i64 %al, %bh
  %p2 = mul i64 %ah, %bl
  %p3 = mul i64 %ah, %bh
  %s1 = shl i64 %p1, 32
  %s2 = shl i64 %p2, 32
  %l0 = add i64 %s1, %s2
  %low = add i64 %l0, %p0
  %r8 = getelementptr i8, ptr %r, i64 8
  %r16 = getelementptr i8, ptr %r, i64 16
  %r24 = getelementptr i8, ptr %r, i64 24
  store i64 %p0, ptr %r
  store i64 %p1, ptr %r8
  store i64 %p2, ptr %r16
  store i64 %low, ptr %r24
  ret void
}

; An arithmetic shift does not give the high half of an unsigned factor.
; CHECK-LABEL: define void @signed_high_part(
; CHECK-NOT: i128
; CHECK: ret void
define void @signed_high_part(i64 %a, i64 %b, ptr %r) {
  %al = and i64 %a, 4294967295
  %ah = ashr i64 %a, 32
  %bl = and i64 %b, 4294967295
  %bh = lshr i64 %b, 32
  %p0 = mul i64 %al, %bl
  %p1 = mul i64 %al, %bh
  %p2 = mul i64 %ah, %bl
  %p3 = mul i64 %ah, %bh
  %p0h = lshr i64 %p0, 32
  %p1l = and i64 %p1, 4294967295
  %p2l = and i64 %p2, 4294967295
  %c0 = add i64 %p0h, %p1l
  %cy = add i64 %c0, %p2l
  %p1h = lshr i64 %p1, 32
  %p2h = lshr i64 %p2, 32
  %cyh = lshr i64 %cy, 32
  %h0 = add i64 %p3, %p1h
  %h1 = add i64 %h0, %p2h
  %high = add i64 %h1, %cyh
  %s1 = shl i64 %p1, 32
  %s2 = shl i64 %p2, 32
  %l0 = add i64 %s1, %s2
  %low = add i64 %l0, %p0
  store i64 %low, ptr %r
  %r8 = getelementptr i8, ptr %r, i64 8
  store i64 %high, ptr %r8
  ret void
}

; In unreachable code an operand may follow its user. Such code is left alone.
; UNREACHABLE-LABEL: define void @unreachable_order(
; UNREACHABLE: dead:
; UNREACHABLE-NEXT: %low = add i64 %shl, %p0
; UNREACHABLE-NEXT: %shl = shl i64 %sum, 32
; UNREACHABLE-NEXT: %sum = add i64 %p1, %p2
define void @unreachable_order(i64 %a, i64 %b, ptr %r) {
entry:
  %al = and i64 %a, 4294967295
  %ah = lshr i64 %a, 32
  %bl = and i64 %b, 4294967295
  %bh = lshr i64 %b, 32
  %p0 = mul i64 %al, %bl
  %p1 = mul i64 %al, %bh
  %p2 = mul i64 %ah, %bl
  %r8 = getelementptr i8, ptr %r, i64 8
  %r16 = getelementptr i8, ptr %r, i64 16
  store i64 %p0, ptr %r
  store i64 %p1, ptr %r8
  store i64 %p2, ptr %r16
  ret void

dead:
  %low = add i64 %shl, %p0
  %shl = shl i64 %sum, 32
  %sum = add i64 %p1, %p2
  store i64 %low, ptr %r
  br label %dead
}
