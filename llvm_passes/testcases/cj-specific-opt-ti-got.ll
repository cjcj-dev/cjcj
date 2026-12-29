; RUN: opt -passes='cj-specific-opt<O2>,verify' -S %s | FileCheck %s
; RUN: opt -cj-ti-got-cache=false -cj-meta-cse=false -passes='cj-specific-opt<O2>,verify' -S %s | FileCheck %s --check-prefix=OFF
target triple = "x86_64-unknown-linux-gnu"

@List.tt = external global i8
@Map.tt = external global i8
@Pair.tt = external global i8
@Int.ti = external global i8
@Str.ti = external global i8
@ConstArgs2 = private unnamed_addr constant [2 x ptr] [ptr @Str.ti, ptr @Int.ti], align 8

declare ptr @CJ_MCC_GetOrCreateTypeInfo(ptr, i32, ptr) #0
declare ptr @CJ_MCC_GetMethodOuterTI(ptr, ptr, i64) #0
declare ptr @CJ_MCC_GetMTable(ptr, ptr) #0
declare void @escape(ptr)
declare void @may_load_lib()
declare void @llvm.memcpy.p0.p0.i64(ptr noalias writeonly captures(none), ptr noalias readonly captures(none), i64, i1 immarg)
declare i32 @__gxx_personality_v0(...)

; Check that module-private zero-initialized GOT globals are emitted.
; CHECK: @[[CELL_LIST_INT:__cj_tigot_[0-9a-f]+]] = internal unnamed_addr global ptr null, align 8
; CHECK: @[[CELL_MAP_STR_INT:__cj_tigot_[0-9a-f]+]] = internal unnamed_addr global ptr null, align 8
; CHECK: @[[CELL_PAIR_STR_INT:__cj_tigot_[0-9a-f]+]] = internal unnamed_addr global ptr null, align 8
; OFF-NOT: @__cj_tigot_

; 1. Positive: 1-arg constant-key GetOrCreateTypeInfo -> lazy GOT cell with
;    acquire load, cold branch weights, cold slow call, release store, and PHI.
; CHECK-LABEL: define ptr @pos_one_arg(
; CHECK: %ti.got.cached = load atomic ptr, ptr @[[CELL_LIST_INT]] acquire, align 8
; CHECK: %ti.got.miss = icmp eq ptr %ti.got.cached, null
; CHECK: br i1 %ti.got.miss, label %ti.got.slow, label %ti.got.cont, !prof ![[PROF:[0-9]+]]
; CHECK: ti.got.slow:
; CHECK: store ptr @Int.ti, ptr %args, align 8
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %args) #[[COLD:[0-9]+]]
; CHECK: store atomic ptr %ti, ptr @[[CELL_LIST_INT]] release, align 8
; CHECK: br label %ti.got.cont
; CHECK: ti.got.cont:
; CHECK-NEXT: %ti.got.res = phi ptr [ %ti.got.cached, %entry ], [ %ti, %ti.got.slow ]
; CHECK: ret ptr %ti.got.res
; OFF-LABEL: define ptr @pos_one_arg(
; OFF-NOT: load atomic
; OFF: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %args)
define ptr @pos_one_arg() gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %args)
  ret ptr %ti
}

; 2. Positive: 2-arg constant-key GetOrCreateTypeInfo with GEP stores.
; CHECK-LABEL: define ptr @pos_two_arg(
; CHECK: %ti.got.cached = load atomic ptr, ptr @[[CELL_MAP_STR_INT]] acquire, align 8
; CHECK: br i1 %ti.got.miss, label %ti.got.slow, label %ti.got.cont, !prof ![[PROF]]
; CHECK: ti.got.slow:
; CHECK: call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Map.tt, i32 2, ptr nonnull %args) #[[COLD]]
; CHECK: store atomic ptr %ti, ptr @[[CELL_MAP_STR_INT]] release, align 8
; CHECK: ti.got.cont:
; CHECK-NEXT: %ti.got.res = phi ptr
define ptr @pos_two_arg() gc "cangjie" {
entry:
  %args = alloca [2 x ptr], align 8
  store ptr @Str.ti, ptr %args, align 8
  %slot1 = getelementptr inbounds i8, ptr %args, i64 8
  store ptr @Int.ti, ptr %slot1, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Map.tt, i32 2, ptr nonnull %args)
  ret ptr %ti
}

; 3. Positive: 2-arg constant-key via memcpy from constant global.
; CHECK-LABEL: define ptr @pos_memcpy_const(
; CHECK: load atomic ptr, ptr @[[CELL_PAIR_STR_INT]] acquire, align 8
; CHECK: store atomic ptr %ti, ptr @[[CELL_PAIR_STR_INT]] release, align 8
define ptr @pos_memcpy_const() gc "cangjie" {
entry:
  %args = alloca [2 x ptr], align 8
  call void @llvm.memcpy.p0.p0.i64(ptr align 8 %args, ptr align 8 @ConstArgs2, i64 16, i1 false)
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Pair.tt, i32 2, ptr nonnull %args)
  ret ptr %ti
}

; 4. Positive: duplicate constant-key GetOrCreateTypeInfo in dominating block and
;    dominated block reuses the first result directly (single GOT load, single call),
;    and shares @CELL_LIST_INT with @pos_one_arg!
; CHECK-LABEL: define ptr @pos_dup_cse_and_share(
; CHECK: load atomic ptr, ptr @[[CELL_LIST_INT]] acquire, align 8
; CHECK: call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a1)
; CHECK-NOT: load atomic
; CHECK-NOT: @CJ_MCC_GetOrCreateTypeInfo
; CHECK: %sel = select i1 %c, ptr %ti.got.res, ptr %ti.got.res
define ptr @pos_dup_cse_and_share(i1 %c) gc "cangjie" {
entry:
  %a1 = alloca [1 x ptr], align 8
  %a2 = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %a1, align 8
  %t1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a1)
  br i1 %c, label %then, label %else
then:
  store ptr @Int.ti, ptr %a2, align 8
  %t2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a2)
  %sel = select i1 %c, ptr %t1, ptr %t2
  ret ptr %sel
else:
  ret ptr %t1
}

; 5. Positive (Opus #4a): intra-block CSE of identical CJ_MCC_GetMethodOuterTI.
; CHECK-LABEL: define ptr @pos_cse_outer_ti(
; CHECK: %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
; CHECK-NOT: @CJ_MCC_GetMethodOuterTI
; CHECK: %sel = select i1 %c, ptr %o1, ptr %o1
define ptr @pos_cse_outer_ti(ptr noundef %t, ptr noundef %itf, i1 %c) gc "cangjie" {
entry:
  %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  %o2 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  %sel = select i1 %c, ptr %o1, ptr %o2
  ret ptr %sel
}

; 6. Negative (Opus #4a): arbitrary call between two GetMethodOuterTI calls
;    must NOT CSE (intervening call could load/unload dynamic extensions).
; CHECK-LABEL: define ptr @neg_cse_outer_ti_intervening_call(
; CHECK: %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
; CHECK: call void @may_load_lib()
; CHECK: %o2 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
define ptr @neg_cse_outer_ti_intervening_call(ptr noundef %t, ptr noundef %itf, i1 %c) gc "cangjie" {
entry:
  %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  call void @may_load_lib()
  %o2 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  %sel = select i1 %c, ptr %o1, ptr %o2
  ret ptr %sel
}

; 7. Negative: dynamic/non-constant arg -> NOT transformed.
; CHECK-LABEL: define ptr @neg_dynamic_arg(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
define ptr @neg_dynamic_arg(ptr %dyn) gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr %dyn, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
  ret ptr %ti
}

; 8. Negative: clobbered alloca slot -> NOT transformed.
; CHECK-LABEL: define ptr @neg_clobbered_slot(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
define ptr @neg_clobbered_slot(ptr %dyn) gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  store ptr %dyn, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
  ret ptr %ti
}

; 9. Negative: escaped alloca -> NOT transformed.
; CHECK-LABEL: define ptr @neg_escaped_alloca(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
define ptr @neg_escaped_alloca() gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  call void @escape(ptr %args)
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
  ret ptr %ti
}

; 10. Negative: NumArgs == 0 -> NOT transformed.
; CHECK-LABEL: define ptr @neg_zero_args(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 0, ptr null)
define ptr @neg_zero_args() gc "cangjie" {
entry:
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 0, ptr null)
  ret ptr %ti
}

; 11. Negative: NumArgs > 4 -> NOT transformed.
; CHECK-LABEL: define ptr @neg_five_args(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 5, ptr %args)
define ptr @neg_five_args() gc "cangjie" {
entry:
  %args = alloca [5 x ptr], align 8
  store [5 x ptr] [ptr @Int.ti, ptr @Int.ti, ptr @Int.ti, ptr @Int.ti, ptr @Int.ti], ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 5, ptr %args)
  ret ptr %ti
}

; 12. Negative: operand bundles -> NOT transformed.
; CHECK-LABEL: define ptr @neg_operand_bundle(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args) [ "deopt"() ]
define ptr @neg_operand_bundle() gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args) [ "deopt"() ]
  ret ptr %ti
}

; 13. Negative: invoke (non-CallInst) -> NOT transformed.
; CHECK-LABEL: define ptr @neg_invoke(
; CHECK-NOT: load atomic
; CHECK: %ti = invoke ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
define ptr @neg_invoke() gc "cangjie" personality ptr @__gxx_personality_v0 {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = invoke ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
          to label %ok unwind label %lpad
ok:
  ret ptr %ti
lpad:
  %lp = landingpad { ptr, i32 } cleanup
  resume { ptr, i32 } %lp
}

; 14. Negative: non-plain call (write memory effect) -> NOT transformed.
; CHECK-LABEL: define ptr @neg_write_effect(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args) #{{[0-9]+}}
define ptr @neg_write_effect() gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args) #1
  ret ptr %ti
}

; 15. Negative: native-interface-fn layout callback -> NOT transformed.
; CHECK-LABEL: define ptr @neg_native_interface_fn(
; CHECK-NOT: load atomic
; CHECK: %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
define ptr @neg_native_interface_fn() #2 gc "cangjie" {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr @List.tt, i32 1, ptr %args)
  ret ptr %ti
}

; 16. Negative (Opus #4a): atomic fence between two GetMethodOuterTI calls
;     must NOT CSE.
; CHECK-LABEL: define ptr @neg_cse_outer_ti_fence(
; CHECK: %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
; CHECK: fence acquire
; CHECK: %o2 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
define ptr @neg_cse_outer_ti_fence(ptr noundef %t, ptr noundef %itf, i1 %c) gc "cangjie" {
entry:
  %o1 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  fence acquire
  %o2 = call ptr @CJ_MCC_GetMethodOuterTI(ptr %t, ptr %itf, i64 0)
  %sel = select i1 %c, ptr %o1, ptr %o2
  ret ptr %sel
}

; 17. Positive: debug record preservation (#dbg_value after call must stay after PHI).
; CHECK-LABEL: define ptr @pos_dbg_record(
; CHECK: ti.got.cont:
; CHECK-NEXT: %ti.got.res = phi ptr
; CHECK-NEXT: #dbg_value(i64 %n,
define ptr @pos_dbg_record(i64 %n) gc "cangjie" !dbg !4 {
entry:
  %args = alloca [1 x ptr], align 8
  store ptr @Int.ti, ptr %args, align 8
  %ti = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %args), !dbg !6
    #dbg_value(i64 %n, !5, !DIExpression(), !6)
  ret ptr %ti, !dbg !6
}

; 18. Positive (Opus #4a): dominator-scoped CSE of dynamic SSA-arg
;     GetOrCreateTypeInfo across distinct allocas, including chained nesting!
; CHECK-LABEL: define ptr @pos_cse_dynamic_ssa_chained(
; CHECK-NOT: load atomic
; CHECK: %box1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a1)
; CHECK: %opt1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Pair.tt, i32 1, ptr nonnull %a2)
; CHECK-NOT: @CJ_MCC_GetOrCreateTypeInfo
; CHECK: %sel = select i1 %c, ptr %opt1, ptr %opt1
define ptr @pos_cse_dynamic_ssa_chained(ptr %tiT, i1 %c) gc "cangjie" {
entry:
  %a1 = alloca [1 x ptr], align 8
  %a2 = alloca [1 x ptr], align 8
  %a3 = alloca [1 x ptr], align 8
  %a4 = alloca [1 x ptr], align 8
  store ptr %tiT, ptr %a1, align 8
  %box1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a1)
  store ptr %box1, ptr %a2, align 8
  %opt1 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Pair.tt, i32 1, ptr nonnull %a2)
  br i1 %c, label %then, label %else
then:
  store ptr %tiT, ptr %a3, align 8
  %box2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @List.tt, i32 1, ptr nonnull %a3)
  store ptr %box2, ptr %a4, align 8
  %opt2 = call ptr @CJ_MCC_GetOrCreateTypeInfo(ptr nonnull @Pair.tt, i32 1, ptr nonnull %a4)
  %sel = select i1 %c, ptr %opt1, ptr %opt2
  ret ptr %sel
else:
  ret ptr %opt1
}

; CHECK: attributes #[[COLD]] = { cold }
; CHECK: ![[PROF]] = !{!"branch_weights", i32 1, i32 1000}

attributes #0 = { nounwind "cj-runtime" "gc-leaf-function" }
attributes #1 = { memory(argmem: write) }
attributes #2 = { "native-interface-fn" }

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "ti_got.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !{})
!4 = distinct !DISubprogram(name: "pos_dbg_record", scope: !1, file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!5 = !DILocalVariable(name: "n", scope: !4, file: !1, line: 2)
!6 = !DILocation(line: 2, scope: !4)
