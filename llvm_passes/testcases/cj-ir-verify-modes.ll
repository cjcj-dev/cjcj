; RUN: opt -cj-ir-verify-fatal=false -passes=cj-ir-verify -disable-output %s 2>&1 | FileCheck %s
; RUN: not opt -cj-ir-verify-pipeline -passes='cangjie-o0' -disable-output %s 2>&1 | FileCheck %s
; RUN: not env CJCJ_VERIFY_IR=1 opt -passes='cangjie-o0' -disable-output %s 2>&1 | FileCheck %s
; RUN: env -u CJCJ_VERIFY_IR opt -passes='cangjie-o0' -disable-output %s 2>&1 | count 0

; The pipelines run the checks only on request.

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

; CHECK: cj-ir-verify: invariant C (gc-pointer-integer-cast) violated in function 'forge'
; CHECK: cj-ir-verify: 1 invariant violation(s) in module
define ptr addrspace(1) @forge(i64 %int) gc "cangjie" {
  %ref = inttoptr i64 %int to ptr addrspace(1)
  ret ptr addrspace(1) %ref
}
