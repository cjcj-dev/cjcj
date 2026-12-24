; The driver names the post-link pipeline by LTO mode and level. Every level must parse, regular LTO must
; keep whole-program devirtualization, and ThinLTO must run its own pipeline.
; RUN: opt -passes='cangjie-lto-postlink<O0>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<O0>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: opt -passes='cangjie-lto-postlink<O1>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<O1>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: opt -passes='cangjie-lto-postlink<O2>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<O2>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: opt -passes='cangjie-lto-postlink<O3>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<O3>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: opt -passes='cangjie-lto-postlink<Os>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<Os>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: opt -passes='cangjie-lto-postlink<Oz>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=FULL
; RUN: opt -passes='cangjie-thinlto-postlink<Oz>' -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=THIN
; RUN: not opt -passes='cangjie-lto-postlink<O4>' -disable-output %s 2>&1 | FileCheck %s --check-prefix=BAD

; FULL: Running pass: WholeProgramDevirtPass
; THIN-NOT: Running pass: WholeProgramDevirtPass
; THIN: Running pass: {{.+}}
; THIN-NOT: Running pass: WholeProgramDevirtPass
; BAD: unknown pass name 'cangjie-lto-postlink<O4>'

define i32 @f(i32 %x) {
  ret i32 %x
}
