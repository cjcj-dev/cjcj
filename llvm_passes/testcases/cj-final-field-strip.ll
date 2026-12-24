; RUN: opt %s -passes=cangjie-o0 -S | FileCheck %s
; RUN: opt %s -passes=cangjie-o1 -S | FileCheck %s
; RUN: opt %s -passes=cangjie-o2 -S | FileCheck %s
; RUN: opt %s -passes=cangjie-o3 -S | FileCheck %s
; RUN: opt %s -passes='cangjie-lto-postlink<O2>' -S | FileCheck %s
; RUN: opt %s -passes='cangjie-thinlto-postlink<O2>' -S | FileCheck %s
; RUN: opt %s -passes=cangjie-lto-prelink -S | FileCheck %s --check-prefix=PRE

; The Full LTO extension point must clean up before the post-link CJ passes,
; independently of the last cleanup immediately before statepoint rewriting.
; RUN: opt %s -passes='cangjie-lto-postlink<O2>' -print-before-all -disable-output 2>&1 | FileCheck %s --check-prefix=FULL
; FULL-LABEL: IR Dump Before CJObjectReuseOpt on field
; FULL: load i64, ptr addrspace(1)
; FULL-NOT: !cj.final
; FULL: ret i64

target triple = "x86_64-unknown-linux-gnu"

; CHECK-LABEL: @field(
; CHECK: load i64, ptr addrspace(1)
; CHECK-NOT: !cj.final
; CHECK: ret i64
; PRE-LABEL: @field(
; PRE: load i64, ptr addrspace(1) %p, {{.*}}!cj.final
define i64 @field(ptr addrspace(1) %p) gc "cangjie" {
  %x = load i64, ptr addrspace(1) %p, align 8, !cj.final !0
  ret i64 %x
}

!0 = !{}
