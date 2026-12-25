; RUN: opt -passes=cj-runtime-lowering -verify-each -S %s | FileCheck %s
; RUN: opt -passes=cj-runtime-lowering -enable-cangjie-new-array-fastpath=false -S %s | FileCheck %s --check-prefix=OFF
; A value array uses its component TypeInfo's size. A matching operand
; alone cannot justify allocating less storage than the runtime expects.
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%Record = type { ptr addrspace(1), i64, i64 }
%Layout = type { i64, [0 x %Record] }
%Small = type { i64, [0 x { i64, i64 }] }

@Record.ti = global %TypeInfo { ptr null, i8 22, i8 1, i16 3, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@Array.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @Record.ti, ptr null, ptr null, ptr null }, !RelatedType !0 #0
@Mismatch.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 16, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @Record.ti, ptr null, ptr null, ptr null }, !RelatedType !1 #0
@External.ti = external global %TypeInfo
@Unknown.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 24, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr @External.ti, ptr null, ptr null, ptr null }, !RelatedType !0 #0

declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)
declare ptr addrspace(1) @llvm.cj.malloc.local.array(ptr, i64, i64)
declare i32 @personality(...)

; OFF-LABEL: define ptr addrspace(1) @record(
; OFF-NOT: !fast_new_array
; OFF: ret ptr addrspace(1)
; CHECK-LABEL: define ptr addrspace(1) @record(
; CHECK: [[N:%.*]] = freeze i64 %n
; CHECK: [[FITS:%.*]] = icmp ult i64 [[N]], 682
; CHECK: br i1 [[FITS]], label %array.fast, label %array.slow
; CHECK: array.fast:
; CHECK: [[PAY:%.*]] = mul nuw i64 [[N]], 24
; CHECK: [[END:%.*]] = add i64 [[PAY]], 23
; CHECK: [[SIZE:%.*]] = and i64 [[END]], -8
; CHECK: [[FAST:%.*]] = call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @Array.ti, i64 [[N]], i64 [[SIZE]]) {{.*}}!fast_new_array
; CHECK: array.slow:
; CHECK: [[SLOW:%.*]] = call noalias ptr addrspace(1) @CJ_MCC_NewArray(ptr @Array.ti, i64 [[N]], i64 poison)
; CHECK-NOT: !fast_new_array
; CHECK: [[RESULT:%.*]] = phi ptr addrspace(1) [ [[FAST]], %array.fast ], [ [[SLOW]], %array.slow ]
; CHECK: ret ptr addrspace(1) [[RESULT]]
define ptr addrspace(1) @record(i64 %n) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Array.ti, i64 %n, i64 24)
  ret ptr addrspace(1) %a
}

; CHECK-LABEL: define void @fallback(
; CHECK-NOT: !fast_new_array
; CHECK: @CJ_MCC_NewArray(ptr @Mismatch.ti, i64 %n, i64 poison)
; CHECK-NEXT: {{.*}}@CJ_MCC_NewArray(ptr @Array.ti, i64 %n, i64 poison)
; CHECK-NEXT: {{.*}}@CJ_MCC_NewArray(ptr @Unknown.ti, i64 %n, i64 poison)
; CHECK-NEXT: {{.*}}@CJ_MCC_NewLocalArray(ptr @Array.ti, i64 %n, i64 poison)
; CHECK-NOT: !fast_new_array
; CHECK: ret void
define void @fallback(i64 %n) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Mismatch.ti, i64 %n, i64 16)
  %b = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Array.ti, i64 %n, i64 8)
  %c = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @Unknown.ti, i64 %n, i64 24)
  %d = call ptr addrspace(1) @llvm.cj.malloc.local.array(ptr @Array.ti, i64 %n, i64 24)
  ret void
}

; Both a TLAB miss and the out-of-range call can throw. Preserve the
; exceptional predecessor values when splitting the original invoke.
; CHECK-LABEL: define ptr addrspace(1) @with_unwind(
; CHECK: array.fast:
; CHECK: invoke noalias ptr addrspace(1) @CJ_MCC_NewArray(
; CHECK-NEXT: to label %entry unwind label %handler, !fast_new_array
; CHECK: array.slow:
; CHECK: invoke noalias ptr addrspace(1) @CJ_MCC_NewArray(
; CHECK-NEXT: to label %entry unwind label %handler
; CHECK-NOT: !fast_new_array
; CHECK: handler:
; CHECK: phi i64 [ %n, %array.slow ], [ %n, %array.fast ]
define ptr addrspace(1) @with_unwind(i64 %n) gc "cangjie" personality ptr @personality {
entry:
  %a = invoke ptr addrspace(1) @llvm.cj.malloc.array(ptr @Array.ti, i64 %n, i64 24)
          to label %ok unwind label %handler
ok:
  ret ptr addrspace(1) %a
handler:
  %length = phi i64 [ %n, %entry ]
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

attributes #0 = { "CFileKlass" "NotModifiableClass" }
!0 = !{%Layout undef}
!1 = !{%Small undef}
