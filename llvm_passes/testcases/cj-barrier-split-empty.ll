; RUN: opt %s -passes=cj-barrier-split,verify -S | FileCheck %s --implicit-check-not=declare

target triple = "x86_64-unknown-linux-gnu"

; CHECK-LABEL: define void @f()
; CHECK-NEXT: ret void
define void @f() {
  ret void
}
