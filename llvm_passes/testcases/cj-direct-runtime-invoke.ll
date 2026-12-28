; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -disable-cj-rewrite-statepoint -passes=cangjie-o2 -S %s | FileCheck %s
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -disable-cj-rewrite-statepoint -passes=cangjie-o0,verify -S %s | FileCheck %s --check-prefix=EDGE

target triple = "x86_64-unknown-linux-gnu"
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32-S128"

declare ptr @CJ_MCC_GetMTable(ptr, ptr)
declare i32 @__gxx_personality_v0(...)

; The legacy entry is presented as an invoke. The direct-runtime lowering must
; keep the replacement valid even when later CFG simplification turns it into a
; call, and pointer result adaptation must follow the replacement call.
; CHECK-LABEL: define ptr @invoke_query(
; CHECK: [[NATIVE:%.*]] = call i64 @_CN9rt_loader15loaderGetMTableHmm(
; CHECK-NEXT: [[RESULT:%.*]] = inttoptr i64 [[NATIVE]] to ptr
; CHECK-NOT: @CJ_MCC_GetMTable
define ptr @invoke_query(ptr %ti, ptr %itf) gc "cangjie" personality ptr @__gxx_personality_v0 {
entry:
  %r = invoke ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
      to label %ok unwind label %unwind
ok:
  ret ptr %r
unwind:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; At O0 the invoke survives. Even with a single predecessor, a conversion in
; the destination would follow the PHI that consumes its result.
; EDGE-LABEL: define ptr @invoke_phi(
; EDGE: [[RAW:%.*]] = invoke i64 @_CN9rt_loader15loaderGetMTableHmm(
; EDGE-NEXT: to label %direct.result unwind label %unwind
; EDGE: direct.result:
; EDGE-NEXT: [[PTR:%.*]] = inttoptr i64 [[RAW]] to ptr
; EDGE-NEXT: br label %ok
; EDGE: ok:
; EDGE-NEXT: %p = phi ptr [ [[PTR]], %direct.result ]
define ptr @invoke_phi(ptr %ti, ptr %itf) gc "cangjie" personality ptr @__gxx_personality_v0 {
entry:
  %r = invoke ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
      to label %ok unwind label %unwind
ok:
  %p = phi ptr [ %r, %entry ]
  ret ptr %p
unwind:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; The bypass path must reach the join without executing the conversion.
; EDGE-LABEL: define ptr @invoke_shared_dest(
; EDGE: br i1 %query, label %lookup, label %join
; EDGE: lookup:
; EDGE: [[RAW:%.*]] = invoke i64 @_CN9rt_loader15loaderGetMTableHmm(
; EDGE-NEXT: to label %direct.result unwind label %unwind
; EDGE: direct.result:
; EDGE-NEXT: [[PTR:%.*]] = inttoptr i64 [[RAW]] to ptr
; EDGE-NEXT: br label %join
; EDGE: join:
; EDGE-NEXT: %p = phi ptr [ [[PTR]], %direct.result ], [ %ti, %entry ]
define ptr @invoke_shared_dest(i1 %query, ptr %ti, ptr %itf) gc "cangjie" personality ptr @__gxx_personality_v0 {
entry:
  br i1 %query, label %lookup, label %join
lookup:
  %r = invoke ptr @CJ_MCC_GetMTable(ptr %ti, ptr %itf)
      to label %join unwind label %unwind
join:
  %p = phi ptr [ %r, %lookup ], [ %ti, %entry ]
  ret ptr %p
unwind:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.CangjieRuntimeABI", i32 1}
