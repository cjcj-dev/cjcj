; RUN: opt -passes=cj-interface-wpd -cj-wpd-interface-vcall-visibility -S %s | FileCheck %s
; An extension on an open class can supply tables constructed by the loader.
; Even the other, final implementation of I must not appear exhaustive.
@Open.ti = global { ptr, i8 } { ptr null, i8 -128 }
@Final.ti = global { ptr, i8 } { ptr null, i8 -128 }
@I.ti = global { ptr, i8 } { ptr null, i8 -127 }
%ED = type { i32, i8, i8, i16, ptr, ptr, ptr, ptr }
@final.ft = private global [1 x ptr] [ptr @f] #0
@open.ft = private global [1 x ptr] [ptr @g] #0
@final = private global %ED { i32 0, i8 1, i8 7, i16 1, ptr @Final.ti, ptr @I.ti, ptr null, ptr @final.ft }, !inheritedType !0, !cj.closed.target !0
@open = private global %ED { i32 0, i8 1, i8 7, i16 1, ptr @Open.ti, ptr @I.ti, ptr null, ptr @open.ft }, !inheritedType !0
declare void @f()
declare void @g()
declare ptr @CJ_MCC_GetMTable(ptr, ptr)
define ptr @lookup(ptr %ti) {
  %mt = call ptr @CJ_MCC_GetMTable(ptr %ti, ptr @I.ti)
  ret ptr %mt
}
attributes #0 = { "CJFuncTable" }
!0 = !{!"I"}

; CHECK-NOT: !vcall_visibility
; CHECK-NOT: llvm.public.type.test
; CHECK: !llvm.module.flags
; CHECK-DAG: !"CJ.InterfaceWPD", i32 1
; CHECK-DAG: !"CJ.OpenInterfaceTables", i32 1
