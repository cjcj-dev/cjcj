; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-runtime-lowering -S < %s | FileCheck %s

target triple = "wasm32-unknown-wasi"
target datalayout = "e-m:e-p:32:32-i64:64-n32:64-S128"

declare ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr)

; CHECK-LABEL: define ptr @wasm32
; CHECK: call ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr %obj)
define ptr @wasm32(ptr %obj) gc "cangjie" {
  %r = call ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr %obj)
  ret ptr %r
}

!llvm.module.flags = !{!0}
!0 = !{i32 2, !"CJ.CangjieRuntimeABI", i32 1}
