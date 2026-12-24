; RUN: opt -passes='function(cj-endian-load-opt,cj-endian-load-opt),verify' -S < %s | FileCheck %s
; RUN: env CJCJ_VERIFY_IR=1 opt -passes=cangjie-o2 -S < %s | FileCheck %s --check-prefix=O2
; RUN: opt -passes='function(cj-endian-load-opt),verify' -mtriple=aarch64-unknown-linux-gnu -S < %s | FileCheck %s --check-prefix=AARCH64

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%Array = type { ptr addrspace(1), i64, i64 }
%WrongAlloca = type { i64, i64, i64 }
%UInt128 = type { [2 x i64] }

@UInt16.ti = external global i8
@UInt32.ti = external global i8
@UInt64.ti = external global i8
@MutableGlobalArray = global %Array zeroinitializer

declare i16 @_CNarXt16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i32 @_CNarXj16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i32 @_CNarXj13readBigEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i64 @_CNarXm13readBigEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i32 @_CNarXi16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr, ...)
declare fastcc i64 @_CNarXl16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare i16 @_CNarXs16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr inalloca(i8))
declare !cj.param.layouts !1 i8 @_CNarXa16readLittleEndianHRNat5ArrayIhE(ptr, ptr, ptr)
declare void @llvm.assume(i1)
declare ptr @unknown_view()
declare void @throw_oob() noreturn
declare void @may_throw() readonly
declare i32 @__cj_personality()
declare void @llvm.memset.p0.i64(ptr nocapture writeonly, i8, i64, i1 immarg)

; ---------------------------------------------------------------------------
; Positive: 2-byte contiguous little-endian load combining in addrspace(1).
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i16 @le16_bytes(
; CHECK-NEXT:    %le.wide = load i16, ptr addrspace(1) %p, align 1
; CHECK-NEXT:    ret i16 %le.wide
; AARCH64-LABEL: define i16 @le16_bytes(
; AARCH64-NEXT:    %le.wide = load i16, ptr addrspace(1) %p, align 1
; AARCH64-NEXT:    ret i16 %le.wide
define i16 @le16_bytes(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; ---------------------------------------------------------------------------
; Positive: 4-byte balanced OR tree (missed by upstream AggressiveInstCombine).
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @le32_balanced(
; CHECK-NEXT:    %le.wide = load i32, ptr addrspace(1) %p, align 1
; CHECK-NEXT:    ret i32 %le.wide
; O2-LABEL: define i32 @le32_balanced(
; O2:            load i32, ptr addrspace(1) %p, align 1
; O2-NOT:        load i16
; O2:            ret i32
define i32 @le32_balanced(ptr addrspace(1) %p) {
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

; ---------------------------------------------------------------------------
; Positive: 8-byte nested two-i32 tree (FlatBufferRuntime ReadU64Unchecked).
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i64 @le64_two_u32(
; CHECK-NEXT:    %le.wide = load i64, ptr addrspace(1) %p, align 1
; CHECK-NEXT:    ret i64 %le.wide
; O2-LABEL: define i64 @le64_two_u32(
; O2:            load i64, ptr addrspace(1) %p, align 1
; O2-NOT:        load i32
; O2:            ret i64
define i64 @le64_two_u32(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %p3 = getelementptr i8, ptr addrspace(1) %p, i64 3
  %p4 = getelementptr i8, ptr addrspace(1) %p, i64 4
  %p5 = getelementptr i8, ptr addrspace(1) %p, i64 5
  %p6 = getelementptr i8, ptr addrspace(1) %p, i64 6
  %p7 = getelementptr i8, ptr addrspace(1) %p, i64 7
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %b2 = load i8, ptr addrspace(1) %p2, align 1
  %b3 = load i8, ptr addrspace(1) %p3, align 1
  %b4 = load i8, ptr addrspace(1) %p4, align 1
  %b5 = load i8, ptr addrspace(1) %p5, align 1
  %b6 = load i8, ptr addrspace(1) %p6, align 1
  %b7 = load i8, ptr addrspace(1) %p7, align 1
  %z0 = zext i8 %b0 to i32
  %z1 = zext i8 %b1 to i32
  %z2 = zext i8 %b2 to i32
  %z3 = zext i8 %b3 to i32
  %s1 = shl i32 %z1, 8
  %s2 = shl i32 %z2, 16
  %s3 = shl i32 %z3, 24
  %lo01 = or i32 %z0, %s1
  %lo012 = or i32 %lo01, %s2
  %lo = or i32 %lo012, %s3
  %z4 = zext i8 %b4 to i32
  %z5 = zext i8 %b5 to i32
  %z6 = zext i8 %b6 to i32
  %z7 = zext i8 %b7 to i32
  %s5 = shl i32 %z5, 8
  %s6 = shl i32 %z6, 16
  %s7 = shl i32 %z7, 24
  %hi01 = or i32 %z4, %s5
  %hi012 = or i32 %hi01, %s6
  %hi = or i32 %hi012, %s7
  %zlo = zext i32 %lo to i64
  %zhi0 = zext i32 %hi to i64
  %zhi = shl i64 %zhi0, 32
  %r = or i64 %zlo, %zhi
  ret i64 %r
}

; ---------------------------------------------------------------------------
; Positive: 4-byte disjoint ADD assembly.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @le32_add_disjoint(
; CHECK-NEXT:    %le.wide = load i32, ptr %p, align 1
; CHECK-NEXT:    ret i32 %le.wide
define i32 @le32_add_disjoint(ptr %p) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %p2 = getelementptr i8, ptr %p, i64 2
  %p3 = getelementptr i8, ptr %p, i64 3
  %b0 = load i8, ptr %p, align 1
  %b1 = load i8, ptr %p1, align 1
  %b2 = load i8, ptr %p2, align 1
  %b3 = load i8, ptr %p3, align 1
  %z0 = zext i8 %b0 to i32
  %z1 = zext i8 %b1 to i32
  %z2 = zext i8 %b2 to i32
  %z3 = zext i8 %b3 to i32
  %s1 = shl i32 %z1, 8
  %s2 = shl i32 %z2, 16
  %s3 = shl i32 %z3, 24
  %lo = add i32 %z0, %s1
  %hi = add i32 %s2, %s3
  %r = add i32 %lo, %hi
  ret i32 %r
}

; ---------------------------------------------------------------------------
; Positive: intervening store to a noalias pointer does not block combining.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @le32_noalias_store(
; CHECK:         store i8 42, ptr %other, align 1
; CHECK-NEXT:    %le.wide = load i32, ptr %p, align 1
; CHECK-NEXT:    ret i32 %le.wide
define i32 @le32_noalias_store(ptr noalias %p, ptr noalias %other) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %p2 = getelementptr i8, ptr %p, i64 2
  %p3 = getelementptr i8, ptr %p, i64 3
  %b0 = load i8, ptr %p, align 1
  store i8 42, ptr %other, align 1
  %b1 = load i8, ptr %p1, align 1
  %b2 = load i8, ptr %p2, align 1
  %b3 = load i8, ptr %p3, align 1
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

; ---------------------------------------------------------------------------
; Positive: std.binary readLittleEndian (2/4/8B) and readBigEndian (4/8B).
; Running the pass twice must be idempotent (only one fast/slow split).
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i16 @std_binary_u16_le(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 2
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i16, ptr addrspace(1) %endian.elem, align 1
; CHECK:       endian.slow:
; CHECK:         call i16 @_CNarXt16readLittleEndianHRNat5ArrayIhE(
; CHECK-NOT:   endian.fast1:
define i16 @std_binary_u16_le(ptr byval(%Array) %buf) {
  %v = call i16 @_CNarXt16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt16.ti, ptr @UInt16.ti)
  ret i16 %v
}

; CHECK-LABEL: define i32 @std_binary_u32_le(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 4
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i32, ptr addrspace(1) %endian.elem, align 1
; CHECK:       endian.slow:
; CHECK:         call i32 @_CNarXj16readLittleEndianHRNat5ArrayIhE(
define i32 @std_binary_u32_le(ptr byval(%Array) %buf) {
  %v = call i32 @_CNarXj16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt32.ti, ptr @UInt32.ti)
  ret i32 %v
}

; CHECK-LABEL: define i64 @std_binary_u64_le(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 8
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i64, ptr addrspace(1) %endian.elem, align 1
; CHECK:       endian.slow:
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
; Native pass-by-value Array parameter, as emitted by AddAggregateParamAttribute.
define i64 @std_binary_u64_le(ptr readonly captures(none) dereferenceable(24) %buf) gc "cangjie" !cj.param.layouts !0 {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i32 @std_binary_u32_be(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 4
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i32, ptr addrspace(1) %endian.elem, align 1
; CHECK:         %endian.bswap = call i32 @llvm.bswap.i32(i32 %endian.load)
; CHECK:       endian.slow:
; CHECK:         call i32 @_CNarXj13readBigEndianHRNat5ArrayIhE(
define i32 @std_binary_u32_be(ptr byval(%Array) %buf) {
  %v = call i32 @_CNarXj13readBigEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt32.ti, ptr @UInt32.ti)
  ret i32 %v
}

; CHECK-LABEL: define i64 @std_binary_u64_be(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 8
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i64, ptr addrspace(1) %endian.elem, align 1
; CHECK:         %endian.bswap = call i64 @llvm.bswap.i64(i64 %endian.load)
; CHECK:       endian.slow:
; CHECK:         call i64 @_CNarXm13readBigEndianHRNat5ArrayIhE(
define i64 @std_binary_u64_be(ptr byval(%Array) %buf) {
  %v = call i64 @_CNarXm13readBigEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; ---------------------------------------------------------------------------
; Positive: InvokeInst preserves unwind edge and normal-dest PHI updates.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i64 @std_binary_u64_le_invoke(
; CHECK:         %endian.inbounds = icmp sge i64 %endian.len, 8
; CHECK:         br i1 %endian.inbounds, label %endian.fast, label %endian.slow
; CHECK:       endian.fast:
; CHECK:         %endian.load = load i64, ptr addrspace(1) %endian.elem, align 1
; CHECK:         br label %endian.cont
; CHECK:       endian.slow:
; CHECK:         %v = invoke i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
; CHECK-NEXT:      to label %endian.cont unwind label %lpad
; CHECK:       endian.cont:
; CHECK:         %endian.val = phi i64 [ %endian.load, %endian.fast ], [ %v, %endian.slow ]
; CHECK:         br label %ok
define i64 @std_binary_u64_le_invoke(ptr byval(%Array) %buf, i1 %flag) personality ptr @__cj_personality {
entry:
  br i1 %flag, label %do_call, label %ok

do_call:
  %v = invoke i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
          to label %ok unwind label %lpad

ok:
  %res = phi i64 [ 0, %entry ], [ %v, %do_call ]
  ret i64 %res

lpad:
  %lp = landingpad { ptr, i32 }
          catch ptr null
  ret i64 -1
}

; ---------------------------------------------------------------------------
; Positive (end-to-end cangjie-o2): UInt128.readLittleEndian merges two
; adjacent 8-byte sliced std.binary calls into a single 16-byte vector load
; with zero external readLittleEndian calls and zero slice allocas/memsets.
; ---------------------------------------------------------------------------
; O2-LABEL: define void @uint128_read_le(
; O2-NOT:     _CNarXm16readLittleEndianHRNat5ArrayIhE
; O2-NOT:     llvm.memset
; O2:         icmp sgt i64 %len, 15
; O2:         load <2 x i64>, ptr addrspace(1)
; O2:         store <2 x i64>
; O2:         ret void
define void @uint128_read_le(ptr noalias sret(%UInt128) %out, ptr %buffer) gc "cangjie" {
entry:
  %slice1 = alloca %Array, align 8
  %slice2 = alloca %Array, align 8
  %len.ptr = getelementptr inbounds %Array, ptr %buffer, i64 0, i32 2
  %len = load i64, ptr %len.ptr, align 8
  %ok1 = icmp sge i64 %len, 8
  br i1 %ok1, label %s1, label %oob

s1:
  call void @llvm.memset.p0.i64(ptr align 8 %slice1, i8 0, i64 24, i1 false)
  %raw = load ptr addrspace(1), ptr %buffer, align 8
  %start.ptr = getelementptr inbounds %Array, ptr %buffer, i64 0, i32 1
  %start = load i64, ptr %start.ptr, align 8
  store ptr addrspace(1) %raw, ptr %slice1, align 8
  %s1.start = getelementptr inbounds %Array, ptr %slice1, i64 0, i32 1
  store i64 %start, ptr %s1.start, align 8
  %s1.len = getelementptr inbounds %Array, ptr %slice1, i64 0, i32 2
  store i64 8, ptr %s1.len, align 8
  %high = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %slice1, ptr @UInt64.ti, ptr @UInt64.ti)
  %ok2 = icmp sge i64 %len, 16
  br i1 %ok2, label %s2, label %oob

s2:
  call void @llvm.memset.p0.i64(ptr align 8 %slice2, i8 0, i64 24, i1 false)
  %start8 = add i64 %start, 8
  store ptr addrspace(1) %raw, ptr %slice2, align 8
  %s2.start = getelementptr inbounds %Array, ptr %slice2, i64 0, i32 1
  store i64 %start8, ptr %s2.start, align 8
  %s2.len = getelementptr inbounds %Array, ptr %slice2, i64 0, i32 2
  store i64 8, ptr %s2.len, align 8
  %low = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %slice2, ptr @UInt64.ti, ptr @UInt64.ti)
  store i64 %high, ptr %out, align 8
  %out.lo = getelementptr inbounds i8, ptr %out, i64 8
  store i64 %low, ptr %out.lo, align 8
  ret void

oob:
  call void @throw_oob()
  unreachable
}

; ---------------------------------------------------------------------------
; Negative: big-endian byte order on a little-endian target must NOT combine
; into an unswapped wide load.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @neg_be32_order(
; CHECK-NOT:     load i32
; CHECK-COUNT-4: load i8
; CHECK:         ret i32
define i32 @neg_be32_order(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %p3 = getelementptr i8, ptr addrspace(1) %p, i64 3
  %b0 = load i8, ptr addrspace(1) %p3, align 1
  %b1 = load i8, ptr addrspace(1) %p2, align 1
  %b2 = load i8, ptr addrspace(1) %p1, align 1
  %b3 = load i8, ptr addrspace(1) %p, align 1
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

; ---------------------------------------------------------------------------
; Negative: non-contiguous offsets must NOT combine across gaps.
; ---------------------------------------------------------------------------
; Strided offsets (0, 2, 4, 6) have no contiguous pair at all.
; CHECK-LABEL: define i32 @neg_non_contiguous_strided(
; CHECK-NOT:     load i32
; CHECK-NOT:     load i16
; CHECK-COUNT-4: load i8
; CHECK:         ret i32
define i32 @neg_non_contiguous_strided(ptr addrspace(1) %p) {
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %p4 = getelementptr i8, ptr addrspace(1) %p, i64 4
  %p6 = getelementptr i8, ptr addrspace(1) %p, i64 6
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b2 = load i8, ptr addrspace(1) %p2, align 1
  %b4 = load i8, ptr addrspace(1) %p4, align 1
  %b6 = load i8, ptr addrspace(1) %p6, align 1
  %z0 = zext i8 %b0 to i32
  %z2 = zext i8 %b2 to i32
  %z4 = zext i8 %b4 to i32
  %z6 = zext i8 %b6 to i32
  %s1 = shl i32 %z2, 8
  %s2 = shl i32 %z4, 16
  %s3 = shl i32 %z6, 24
  %lo = or i32 %z0, %s1
  %hi = or i32 %s2, %s3
  %r = or i32 %lo, %hi
  ret i32 %r
}

; Gap at byte 3 (0, 1, 2, 4) must NOT widen to load i32.
; CHECK-LABEL: define i32 @neg_non_contiguous_gap(
; CHECK-NOT:     load i32
; CHECK:         ret i32
define i32 @neg_non_contiguous_gap(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %p4 = getelementptr i8, ptr addrspace(1) %p, i64 4
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %b2 = load i8, ptr addrspace(1) %p2, align 1
  %b4 = load i8, ptr addrspace(1) %p4, align 1
  %z0 = zext i8 %b0 to i32
  %z1 = zext i8 %b1 to i32
  %z2 = zext i8 %b2 to i32
  %z4 = zext i8 %b4 to i32
  %s1 = shl i32 %z1, 8
  %s2 = shl i32 %z2, 16
  %s3 = shl i32 %z4, 24
  %lo = or i32 %z0, %s1
  %hi = or i32 %s2, %s3
  %r = or i32 %lo, %hi
  ret i32 %r
}

; ---------------------------------------------------------------------------
; Negative: 3-byte read must NOT widen to an out-of-bounds 4-byte load.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @neg_three_bytes_no_overread(
; CHECK-NOT:     load i32
; CHECK:         ret i32
define i32 @neg_three_bytes_no_overread(ptr addrspace(1) %p) {
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %p2 = getelementptr i8, ptr addrspace(1) %p, i64 2
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %b2 = load i8, ptr addrspace(1) %p2, align 1
  %z0 = zext i8 %b0 to i32
  %z1 = zext i8 %b1 to i32
  %z2 = zext i8 %b2 to i32
  %s1 = shl i32 %z1, 8
  %s2 = shl i32 %z2, 16
  %lo = or i32 %z0, %s1
  %r = or i32 %lo, %s2
  ret i32 %r
}

; ---------------------------------------------------------------------------
; Negative: intervening aliasing store between loads must NOT combine.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i32 @neg_aliasing_store(
; CHECK-NOT:     load i32
; CHECK-COUNT-4: load i8
; CHECK:         ret i32
define i32 @neg_aliasing_store(ptr %p, ptr %q) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %p2 = getelementptr i8, ptr %p, i64 2
  %p3 = getelementptr i8, ptr %p, i64 3
  %b0 = load i8, ptr %p, align 1
  store i8 99, ptr %q, align 1
  %b1 = load i8, ptr %p1, align 1
  %b2 = load i8, ptr %p2, align 1
  %b3 = load i8, ptr %p3, align 1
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

; ---------------------------------------------------------------------------
; Negative: intervening potentially-throwing call must NOT be crossed.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i16 @neg_may_throw_between(
; CHECK-NOT:     load i16
; CHECK-COUNT-2: load i8
; CHECK:         ret i16
define i16 @neg_may_throw_between(ptr %p) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %b0 = load i8, ptr %p, align 1
  call void @may_throw()
  %b1 = load i8, ptr %p1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; ---------------------------------------------------------------------------
; Negative: loads separated by per-element bounds checks (different BBs)
; must NOT be combined across the possible out-of-bounds trap.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i16 @neg_bounds_check_separate_bbs(
; CHECK-NOT:     load i16
; CHECK:         load i8, ptr addrspace(1) %p, align 1
; CHECK:         br i1 %ok1, label %bb1, label %oob
; CHECK:         load i8, ptr addrspace(1) %p1, align 1
; CHECK:         ret i16
define i16 @neg_bounds_check_separate_bbs(ptr addrspace(1) %p, i64 %len) {
entry:
  %ok0 = icmp ult i64 0, %len
  br i1 %ok0, label %bb0, label %oob

bb0:
  %b0 = load i8, ptr addrspace(1) %p, align 1
  %ok1 = icmp ult i64 1, %len
  br i1 %ok1, label %bb1, label %oob

bb1:
  %p1 = getelementptr i8, ptr addrspace(1) %p, i64 1
  %b1 = load i8, ptr addrspace(1) %p1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r

oob:
  call void @throw_oob()
  unreachable
}

; ---------------------------------------------------------------------------
; Negative: volatile, atomic, sext, and mixed-addrspace loads must NOT combine.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i16 @neg_volatile(
; CHECK-NOT:     load i16
; CHECK:         load volatile i8
; CHECK:         ret i16
define i16 @neg_volatile(ptr %p) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %b0 = load volatile i8, ptr %p, align 1
  %b1 = load i8, ptr %p1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; CHECK-LABEL: define i16 @neg_atomic(
; CHECK-NOT:     load i16
; CHECK:         load atomic i8
; CHECK:         ret i16
define i16 @neg_atomic(ptr %p) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %b0 = load atomic i8, ptr %p acquire, align 1
  %b1 = load i8, ptr %p1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; CHECK-LABEL: define i16 @neg_sext(
; CHECK-NOT:     load i16
; CHECK:         sext i8 %b0 to i16
; CHECK:         ret i16
define i16 @neg_sext(ptr %p) {
  %p1 = getelementptr i8, ptr %p, i64 1
  %b0 = load i8, ptr %p, align 1
  %b1 = load i8, ptr %p1, align 1
  %e0 = sext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %e0, %s1
  ret i16 %r
}

; CHECK-LABEL: define i16 @neg_mixed_addrspace(
; CHECK-NOT:     load i16
; CHECK-COUNT-2: load i8
; CHECK:         ret i16
define i16 @neg_mixed_addrspace(ptr %p0, ptr addrspace(1) %p1) {
  %q1 = getelementptr i8, ptr addrspace(1) %p1, i64 1
  %b0 = load i8, ptr %p0, align 1
  %b1 = load i8, ptr addrspace(1) %q1, align 1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; ---------------------------------------------------------------------------
; Negative: unsafe Array storage / optsize / already-cold std.binary calls.
; ---------------------------------------------------------------------------
; CHECK-LABEL: define i64 @neg_std_binary_mutable_global(
; CHECK-NOT:     endian.fast
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_std_binary_mutable_global() {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr @MutableGlobalArray, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_std_binary_as1_cast(
; CHECK-NOT:     endian.fast
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_std_binary_as1_cast(ptr addrspace(1) %obj) {
  %cast = addrspacecast ptr addrspace(1) %obj to ptr
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %cast, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_std_binary_wrong_alloca(
; CHECK-NOT:     endian.fast
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_std_binary_wrong_alloca() {
  %a = alloca %WrongAlloca, align 8
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %a, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_std_binary_optsize(
; CHECK-NOT:     endian.fast
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_std_binary_optsize(ptr byval(%Array) %buf) optsize {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_std_binary_already_cold(
; CHECK-NOT:     endian.fast
; CHECK:         call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_std_binary_already_cold(ptr byval(%Array) %buf) {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti) #0
  ret i64 %v
}

; The assume in %separate does not dominate %work. When p == q, widening
; after the store would use 0x99 instead of the original low byte.
; CHECK-LABEL: define i16 @neg_assume_on_other_path(
; CHECK:       endian.fast:
; CHECK:       endian.cont:
; CHECK-NOT:     le.wide
; CHECK:         %b0 = load i8, ptr %p, align 1
; CHECK-NEXT:    store i8 -103, ptr %q, align 1
; CHECK-NEXT:    %b1 = load i8, ptr %p1, align 1
; CHECK:         %r = or i16
; CHECK-NEXT:    ret i16 %r
define i16 @neg_assume_on_other_path(i1 %flag, ptr %p, ptr %q, ptr byval(%Array) %buf, ptr %ti) {
entry:
  br i1 %flag, label %separate, label %work

separate:
  call void @llvm.assume(i1 true) [ "separate_storage"(ptr %p, ptr %q) ]
  ret i16 0

work:
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr %ti, ptr %ti)
  %p1 = getelementptr i8, ptr %p, i64 1
  %b0 = load i8, ptr %p
  store i8 -103, ptr %q
  %b1 = load i8, ptr %p1
  %z0 = zext i8 %b0 to i16
  %z1 = zext i8 %b1 to i16
  %s1 = shl i16 %z1, 8
  %r = or i16 %z0, %s1
  ret i16 %r
}

; CHECK-LABEL: define i64 @typed_stack_view(
; CHECK:       endian.fast:
; CHECK:         %endian.raw = load ptr addrspace(1), ptr %buf
define i64 @typed_stack_view() {
  %buf = alloca %Array, align 8
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; Both paths have a typed view at the selected offset.
; CHECK-LABEL: define i64 @typed_merged_views(
; CHECK:       endian.fast:
; CHECK:         %endian.raw = load ptr addrspace(1), ptr %buf
define i64 @typed_merged_views(i1 %flag) {
entry:
  %a = alloca %Array
  %b = alloca [2 x %Array]
  %second = getelementptr [2 x %Array], ptr %b, i64 0, i64 1
  %sel = select i1 %flag, ptr %a, ptr %second
  br i1 %flag, label %other, label %join
other:
  br label %join
join:
  %buf = phi ptr [ %sel, %entry ], [ %a, %other ]
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_select_global(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_select_global(i1 %flag) {
  %stack = alloca %Array
  %buf = select i1 %flag, ptr @MutableGlobalArray, ptr %stack
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_phi_global(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_phi_global(i1 %flag) {
entry:
  %stack = alloca %Array
  br i1 %flag, label %other, label %join
other:
  br label %join
join:
  %buf = phi ptr [ @MutableGlobalArray, %entry ], [ %stack, %other ]
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_loaded_view(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_loaded_view(ptr %slot) {
  %buf = load ptr, ptr %slot
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_untyped_storage(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_untyped_storage() {
  %buf = alloca [24 x i8], align 8
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; The same base occurs twice. Checking only the first visited offset is unsafe.
; CHECK-LABEL: define i64 @neg_mixed_offsets(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_mixed_offsets(i1 %flag) {
  %stack = alloca [2 x %Array]
  %wrong = getelementptr i8, ptr %stack, i64 8
  %buf = select i1 %flag, ptr %wrong, ptr %stack
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_unknown_arg(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_unknown_arg(ptr %buf) {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; readonly and dereferenceable alone do not identify a GC-visible Array slot.
; CHECK-LABEL: define i64 @neg_missing_param_layout(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_missing_param_layout(ptr noalias readonly dereferenceable(24) %buf) gc "cangjie" {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; The fast path's field GEPs are invalid uses of a swifterror argument.
; Keep O2 statepoint rewriting from dropping the call's swifterror attribute.
; CHECK-LABEL: define i64 @neg_swifterror(
; CHECK-NEXT:    %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr swifterror %buf, ptr @UInt64.ti, ptr @UInt64.ti)
; CHECK-NEXT:    ret i64 %v
define i64 @neg_swifterror(ptr swifterror readonly dereferenceable(24) %buf) gc "cangjie" !cj.param.layouts !0 {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr swifterror %buf, ptr @UInt64.ti, ptr @UInt64.ti) "gc-leaf-function"
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_call_view(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_call_view() {
  %buf = call ptr @unknown_view()
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_inttoptr_view(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
define i64 @neg_inttoptr_view(i64 %addr) {
  %buf = inttoptr i64 %addr to ptr
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_nobuiltin(
; CHECK-NOT:     endian.
; CHECK:         %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(
; CHECK-NEXT:    ret i64 %v
define i64 @neg_nobuiltin(ptr byval(%Array) %buf) {
  %v = call i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti) nobuiltin
  ret i64 %v
}

; CHECK-LABEL: define i32 @neg_vararg(
; CHECK-NOT:     endian.
; CHECK:         ret i32 %v
define i32 @neg_vararg(ptr byval(%Array) %buf) {
  %v = call i32 (ptr, ptr, ptr, ...) @_CNarXi16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt32.ti, ptr @UInt32.ti)
  ret i32 %v
}

; CHECK-LABEL: define i64 @neg_fastcc(
; CHECK-NOT:     endian.
; CHECK:         ret i64 %v
define i64 @neg_fastcc(ptr byval(%Array) %buf) {
  %v = call fastcc i64 @_CNarXl16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i64 @neg_cc_mismatch(
; CHECK-NOT:     endian.
; CHECK:         ret i64 %v
define i64 @neg_cc_mismatch(ptr byval(%Array) %buf) {
  %v = call fastcc i64 @_CNarXm16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt64.ti, ptr @UInt64.ti)
  ret i64 %v
}

; CHECK-LABEL: define i16 @neg_inalloca(
; CHECK-NOT:     endian.
; CHECK:         ret i16 %v
define i16 @neg_inalloca(ptr byval(%Array) %buf) {
  %ti = alloca inalloca i8
  %v = call i16 @_CNarXs16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt16.ti, ptr inalloca(i8) %ti)
  ret i16 %v
}

; CHECK-LABEL: define i8 @neg_decl_layout(
; CHECK-NOT:     endian.
; CHECK:         ret i8 %v
define i8 @neg_decl_layout(ptr byval(%Array) %buf) {
  %v = call i8 @_CNarXa16readLittleEndianHRNat5ArrayIhE(ptr %buf, ptr @UInt16.ti, ptr @UInt16.ti)
  ret i8 %v
}

attributes #0 = { cold }

!0 = !{i32 0, %Array undef}
!1 = !{i32 0, %WrongAlloca undef}
