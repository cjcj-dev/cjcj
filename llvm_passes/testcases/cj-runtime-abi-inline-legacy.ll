; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-runtime-lowering -S < %s | FileCheck %s

target triple = "x86_64-unknown-linux-gnu"
declare ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr)

; CHECK-LABEL: define ptr @legacy
; CHECK: call ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr %obj)
define ptr @legacy(ptr %obj) gc "cangjie" {
  %r = call ptr @_CN6rt_obj16rtObjGetObjClassHPu(ptr %obj)
  ret ptr %r
}
