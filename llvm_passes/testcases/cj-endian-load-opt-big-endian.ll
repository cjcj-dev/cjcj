; RUN: opt -passes='function(cj-endian-load-opt),verify' -S < %s | FileCheck %s

; On a big-endian target, neither std.binary little-endian fast paths nor
; contiguous little-endian byte-load combining may produce an unswapped wide load.
target datalayout = "E-m:e-p270:32:32-p271:32:32-p272:64:64-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128"
target triple = "aarch64_be-unknown-linux-gnu"

%Array = type { ptr addrspace(1), i64, i64 }
@UInt64.ti = external global i8
declare i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)

; CHECK-LABEL: define i32 @big_endian_target_no_le_combine(
; CHECK-NOT:     load i32
; CHECK-NOT:     load i16
; CHECK-COUNT-4: load i8
; CHECK:         ret i32
define i32 @big_endian_target_no_le_combine(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %p3 = getelementptr i8, ptr addrspace(1) %p, i64 3
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %b2 = load i8, ptr addrspace(1) %p2, align 1
  %b3 = load i8, ptr addrspace(1) %p3, align 1
  %z0 = zext i8 %b0 to i32
  %z1 = zext i8 %b1 to i32
  %z2 = zext i8 %b2 to i32
  %z3 = zext i8 %b3 to i32
  %s1 = shl i32 %z1, 8
  %s2 = shl i32 %z2, 16
  %s3 = shl i32 %z3, 24
  %lo = or i32 %z0, %s1
  %hi = or i32 %s2, %s3
  %r = or i32 %lo, %hi
  ret i32 %r
}

; CHECK-LABEL: define i64 @big_endian_target_no_std_binary_fastpath(
; CHECK-NOT:     endian.fast
; CHECK-NOT:     load i64
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
; CHECK:         ret i64
define i64 @big_endian_target_no_std_binary_fastpath(ptr byval(%Array) %buf) {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}
