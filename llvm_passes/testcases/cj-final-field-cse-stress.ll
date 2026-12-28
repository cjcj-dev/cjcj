; RUN: awk '/^  ; PTRS/ { for (i=0;i<512;i++) print "  %q" i " = getelementptr i64, ptr addrspace(1) %a, i64 " i } \
; RUN:      /^  ; LOADS/ { for (i=0;i<512;i++) print "  %v" i " = load i64, ptr addrspace(1) %q" i ", !cj.final !0" } \
; RUN:      /^  ; CALLS/ { for (i=0;i<2048;i++) print "  call void @ordinary()" } { print }' %s | \
; RUN:   opt -passes='function(cj-final-field-cse),verify' -S | FileCheck %s

; Every distinct field except the first hoists past the ordinary calls.
; CHECK-LABEL: @stress(
; CHECK: entry:
; CHECK-NOT: %v0 =
; CHECK-COUNT-511: = load i64
; CHECK-NEXT: br label %loop
; CHECK: loop:
; CHECK-NEXT: %v0 = load i64
; CHECK-NOT: load i64
; CHECK: store i64 0,
declare void @ordinary()
define void @stress(ptr addrspace(1) %a, i1 %again) {
entry:
  ; PTRS
  br label %loop
loop:
  ; LOADS
  ; CALLS
  store i64 0, ptr addrspace(1) %a
  br i1 %again, label %loop, label %exit
exit:
  ret void
}
!0 = !{}
