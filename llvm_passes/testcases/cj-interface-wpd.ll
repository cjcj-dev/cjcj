; RUN: split-file %s %t
; RUN: opt -passes='cj-interface-wpd' -cj-wpd-interface-vcall-visibility -S %t/single.ll | FileCheck %s --check-prefix=META
; RUN: opt -passes='cj-interface-wpd' -S %t/single.ll | FileCheck %s --check-prefix=NOVIS
; RUN: opt --module-summary -passes='cj-interface-wpd' -cj-wpd-interface-vcall-visibility %t/single.ll -o %t/single.bc
; RUN: opt --module-summary -passes='cj-interface-wpd' -cj-wpd-interface-vcall-visibility %t/multi.ll -o %t/multi.bc
; RUN: llvm-lto2 run -filetype=null -save-temps -whole-program-visibility -o %t/out_vis %t/single.bc \
; RUN:   -r %t/single.bc,caller_single,px \
; RUN:   -r %t/single.bc,only_impl_work,p \
; RUN:   -r %t/single.bc,CJ_MCC_GetMTable, \
; RUN:   -r %t/single.bc,ilib:IWork.ti,px \
; RUN:   -r %t/single.bc,ilib:ISub.ti,px \
; RUN:   -r '%t/single.bc,ilib:IGen<Int64>.ti,px' \
; RUN:   -r %t/single.bc,iapp:OnlyImpl.ti,px
; RUN: llvm-dis %t/out_vis.1.4.opt.bc -o - | FileCheck %s --check-prefix=DEVIRT
; RUN: llvm-lto2 run -filetype=null -save-temps -o %t/out_novis %t/single.bc \
; RUN:   -r %t/single.bc,caller_single,px \
; RUN:   -r %t/single.bc,only_impl_work,p \
; RUN:   -r %t/single.bc,CJ_MCC_GetMTable, \
; RUN:   -r %t/single.bc,ilib:IWork.ti,px \
; RUN:   -r %t/single.bc,ilib:ISub.ti,px \
; RUN:   -r '%t/single.bc,ilib:IGen<Int64>.ti,px' \
; RUN:   -r %t/single.bc,iapp:OnlyImpl.ti,px
; RUN: llvm-dis %t/out_novis.1.4.opt.bc -o - | FileCheck %s --check-prefix=FAILCLOSED
; RUN: llvm-lto2 run -filetype=null -save-temps -whole-program-visibility -o %t/out_multi %t/multi.bc \
; RUN:   -r %t/multi.bc,caller_multi,px \
; RUN:   -r %t/multi.bc,impl_a_work,p \
; RUN:   -r %t/multi.bc,impl_b_work,p \
; RUN:   -r %t/multi.bc,CJ_MCC_GetMTable, \
; RUN:   -r %t/multi.bc,ilib:IMulti.ti,px \
; RUN:   -r %t/multi.bc,iapp:ImplA.ti,px \
; RUN:   -r %t/multi.bc,iapp:ImplB.ti,px
; RUN: llvm-dis %t/out_multi.1.4.opt.bc -o - | FileCheck %s --check-prefix=MULTI

;--- single.ll
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8 }
%ExtensionDef = type { i32, i8, i8, i16, ptr, ptr, ptr, ptr }

@"ilib:IWork.ti" = global %TypeInfo { ptr null, i8 -127 }
@"ilib:ISub.ti" = global %TypeInfo { ptr null, i8 -127 }
@"ilib:IGen<Int64>.ti" = global %TypeInfo { ptr null, i8 -127 }
@"iapp:OnlyImpl.ti" = global %TypeInfo { ptr null, i8 -128 }

; Self-interface template and sub-interface template must stay untyped.
; META: @"ilib:IWork_ed_ilib:IWork.ft" = private global [2 x ptr] [ptr null, ptr inttoptr (i64 1 to ptr)] #0{{$}}
; META: @"ilib:ISub_ed_ilib:IWork.ft" = private global [2 x ptr] [ptr null, ptr inttoptr (i64 1 to ptr)] #0{{$}}
; Generic interface table must stay untyped.
; META: @"iapp:OnlyImpl_ed_ilib:IGen<Int64>.ft" = private global [2 x ptr] [ptr @only_impl_work, ptr inttoptr (i64 1 to ptr)] #0{{$}}
; Concrete non-generic interface table gets !type and public !vcall_visibility.
; META: @"iapp:OnlyImpl_ed_ilib:IWork.ft" = private constant [2 x ptr] [ptr @only_impl_work, ptr inttoptr (i64 1 to ptr)], !type ![[MT:[0-9]+]], !vcall_visibility ![[VIS:[0-9]+]] #0
; NOVIS: @"iapp:OnlyImpl_ed_ilib:IWork.ft" = private constant [2 x ptr] [ptr @only_impl_work, ptr inttoptr (i64 1 to ptr)], !type ![[MT:[0-9]+]] #0{{$}}

@"ilib:IWork_ed_ilib:IWork.ft" = private global [2 x ptr] [ptr null, ptr inttoptr (i64 1 to ptr)] #0
@"ilib:IWork_ed_ilib:IWork" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"ilib:IWork.ti", ptr @"ilib:IWork.ti", ptr null, ptr @"ilib:IWork_ed_ilib:IWork.ft" }, !inheritedType !0

@"ilib:ISub_ed_ilib:IWork.ft" = private global [2 x ptr] [ptr null, ptr inttoptr (i64 1 to ptr)] #0
@"ilib:ISub_ed_ilib:IWork" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"ilib:ISub.ti", ptr @"ilib:IWork.ti", ptr null, ptr @"ilib:ISub_ed_ilib:IWork.ft" }, !inheritedType !0

@"iapp:OnlyImpl_ed_ilib:IGen<Int64>.ft" = private global [2 x ptr] [ptr @only_impl_work, ptr inttoptr (i64 1 to ptr)] #0
@"iapp:OnlyImpl_ed_ilib:IGen<Int64>" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"iapp:OnlyImpl.ti", ptr @"ilib:IGen<Int64>.ti", ptr null, ptr @"iapp:OnlyImpl_ed_ilib:IGen<Int64>.ft" }, !inheritedType !0, !cj.closed.target !0

@"iapp:OnlyImpl_ed_ilib:IWork.ft" = private global [2 x ptr] [ptr @only_impl_work, ptr inttoptr (i64 1 to ptr)] #0
@"iapp:OnlyImpl_ed_ilib:IWork" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"iapp:OnlyImpl.ti", ptr @"ilib:IWork.ti", ptr null, ptr @"iapp:OnlyImpl_ed_ilib:IWork.ft" }, !inheritedType !0, !cj.closed.target !0

@llvm.used = appending global [4 x ptr] [
  ptr @"ilib:IWork_ed_ilib:IWork",
  ptr @"ilib:ISub_ed_ilib:IWork",
  ptr @"iapp:OnlyImpl_ed_ilib:IGen<Int64>",
  ptr @"iapp:OnlyImpl_ed_ilib:IWork"
], section "llvm.metadata"

declare ptr @CJ_MCC_GetMTable(ptr, ptr)
declare ptr @llvm.cj.vfe.info(ptr, metadata, i64)

define i64 @only_impl_work(ptr %this, i64 %x) noinline {
  %r = add i64 %x, 7
  ret i64 %r
}

; META-LABEL: define i64 @caller_single(
; META: %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @"ilib:IWork.ti")
; META-NEXT: %[[TT:[0-9]+]] = call i1 @llvm.public.type.test(ptr %mt, metadata !"_CJT.mt.ilib:IWork")
; META-NEXT: call void @llvm.assume(i1 %[[TT]])
; META: ![[MT]] = !{i64 0, !"_CJT.mt.ilib:IWork"}
; META: ![[VIS]] = !{i64 0}

; DEVIRT-LABEL: define i64 @caller_single(
; DEVIRT: call i64 @only_impl_work(ptr {{.*}}, i64 %x)

; FAILCLOSED-LABEL: define i64 @caller_single(
; FAILCLOSED-NOT: call i64 @only_impl_work(
; FAILCLOSED: call i64 %

define i64 @caller_single(ptr %ti, ptr %obj, i64 %x) {
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @"ilib:IWork.ti")
  %fp = load ptr, ptr %mt, align 8
  %res = call i64 %fp(ptr %obj, i64 %x)
  ret i64 %res
}

attributes #0 = { "CJFuncTable" }
!0 = !{!"ilib:IWork"}

;--- multi.ll
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8 }
%ExtensionDef = type { i32, i8, i8, i16, ptr, ptr, ptr, ptr }

@"ilib:IMulti.ti" = global %TypeInfo { ptr null, i8 -127 }
@"iapp:ImplA.ti" = global %TypeInfo { ptr null, i8 -128 }
@"iapp:ImplB.ti" = global %TypeInfo { ptr null, i8 -128 }

@"iapp:ImplA_ed_ilib:IMulti.ft" = private global [2 x ptr] [ptr @impl_a_work, ptr inttoptr (i64 1 to ptr)] #0
@"iapp:ImplA_ed_ilib:IMulti" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"iapp:ImplA.ti", ptr @"ilib:IMulti.ti", ptr null, ptr @"iapp:ImplA_ed_ilib:IMulti.ft" }, !inheritedType !0, !cj.closed.target !0

@"iapp:ImplB_ed_ilib:IMulti.ft" = private global [2 x ptr] [ptr @impl_b_work, ptr inttoptr (i64 1 to ptr)] #0
@"iapp:ImplB_ed_ilib:IMulti" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"iapp:ImplB.ti", ptr @"ilib:IMulti.ti", ptr null, ptr @"iapp:ImplB_ed_ilib:IMulti.ft" }, !inheritedType !0, !cj.closed.target !0

@llvm.used = appending global [2 x ptr] [
  ptr @"iapp:ImplA_ed_ilib:IMulti",
  ptr @"iapp:ImplB_ed_ilib:IMulti"
], section "llvm.metadata"

declare ptr @CJ_MCC_GetMTable(ptr, ptr)

define i64 @impl_a_work(ptr %this, i64 %x) noinline {
  %r = add i64 %x, 1
  ret i64 %r
}

define i64 @impl_b_work(ptr %this, i64 %x) noinline {
  %r = add i64 %x, 2
  ret i64 %r
}

; MULTI-LABEL: define i64 @caller_multi(
; MULTI-NOT: call i64 @impl_a_work(
; MULTI-NOT: call i64 @impl_b_work(
; MULTI: call i64 %

define i64 @caller_multi(ptr %ti, ptr %obj, i64 %x) {
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @"ilib:IMulti.ti")
  %fp = load ptr, ptr %mt, align 8
  %res = call i64 %fp(ptr %obj, i64 %x)
  ret i64 %res
}

attributes #0 = { "CJFuncTable" }
!0 = !{!"ilib:IMulti"}
