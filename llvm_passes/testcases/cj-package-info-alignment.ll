; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-fill-metadata -S < %s | FileCheck %s
;
; The loader advances by the 16-byte rounded size, even for the final record.
; The 72-byte header needs an uncounted tail slot inside the section boundary.
; CHECK: %test.pkgInfoType = type { ptr, i32, i32, i32, i32, i64, ptr, ptr, ptr, ptr, ptr, ptr }
; CHECK: @test.packageInfo = global %test.pkgInfoType { ptr null, i32 0, i32 0, i32 0, i32 0,
; CHECK-SAME: ptr null, ptr null, ptr null }, no_sanitize_address, align 16

target triple = "x86_64-unknown-linux-gnu"

!pkg_info = !{!0}
!0 = !{i1 true, !"1", !"test", !"test", !"test", !""}
