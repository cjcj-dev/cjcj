; RUN: opt -passes='cangjie-thinlto-prelink' -cj-wpd-interface-type-tests -cj-wpd-interface-vcall-visibility -S %s | FileCheck %s --check-prefix=ON
; RUN: opt -passes='cangjie-thinlto-prelink' -S %s | FileCheck %s --check-prefix=OFF

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8 }
%ExtensionDef = type { i32, i8, i8, i16, ptr, ptr, ptr, ptr }

@"p:IFoo.ti" = global %TypeInfo { ptr null, i8 -127 }
@"p:Impl.ti" = global %TypeInfo { ptr null, i8 -128 }

@"p:Impl_ed_p:IFoo.ft" = private global [2 x ptr] [ptr @impl_foo, ptr inttoptr (i64 1 to ptr)] #0
@"p:Impl_ed_p:IFoo" = private global %ExtensionDef { i32 0, i8 1, i8 7, i16 1, ptr @"p:Impl.ti", ptr @"p:IFoo.ti", ptr null, ptr @"p:Impl_ed_p:IFoo.ft" }, !inheritedType !0, !cj.closed.target !0

@llvm.used = appending global [1 x ptr] [ptr @"p:Impl_ed_p:IFoo"], section "llvm.metadata"

declare ptr @CJ_MCC_GetMTable(ptr, ptr)

define i64 @impl_foo(ptr %this, i64 %x) noinline {
  %r = add i64 %x, 3
  ret i64 %r
}

; ON: @"p:Impl_ed_p:IFoo.ft" = private constant [2 x ptr] [ptr @impl_foo, ptr inttoptr (i64 1 to ptr)], !type ![[MT:[0-9]+]], !vcall_visibility ![[VIS:[0-9]+]]
; ON-LABEL: define i64 @call_iface(
; ON: call i1 @llvm.public.type.test(ptr %mt, metadata !"_CJT.mt.p:IFoo")
; ON: ![[MT]] = !{i64 0, !"_CJT.mt.p:IFoo"}
; ON: ![[VIS]] = !{i64 0}

; OFF: @"p:Impl_ed_p:IFoo.ft" = private global [2 x ptr] [ptr @impl_foo, ptr inttoptr (i64 1 to ptr)], !guid !{{[0-9]+}} #0{{$}}
; OFF-LABEL: define i64 @call_iface(
; OFF-NOT: llvm.public.type.test

define i64 @call_iface(ptr %ti, ptr %obj, i64 %x) {
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @"p:IFoo.ti")
  %fp = load ptr, ptr %mt, align 8
  %res = call i64 %fp(ptr %obj, i64 %x)
  ret i64 %res
}

attributes #0 = { "CJFuncTable" }
!0 = !{!"p:IFoo"}
