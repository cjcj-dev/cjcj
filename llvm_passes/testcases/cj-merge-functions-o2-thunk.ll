; MergeFunctions runs in the O2 and O3 pipelines, and its thunks forward with a
; tail call. That call becomes a statepoint, and lowering a tail statepoint drops
; the caller's return sequence: the thunk ends in int3 instead of ret.
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cangjie-o2 -S < %s | FileCheck %s --check-prefix=IR
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cangjie-o3 -S < %s | FileCheck %s --check-prefix=IR
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cangjie-o2 < %s | llc -O2 -trap-unreachable \
; RUN:   | FileCheck %s --check-prefix=ASM

target triple = "x86_64-unknown-linux-gnu"

declare void @work(ptr, ptr addrspace(1)) gc "cangjie"
declare i32 @pers(...)

; LLVM only writes a thunk for a Cangjie function with more than ten
; instructions in its entry block.
; IR-LABEL: define void @first(
; IR-LABEL: define void @layout_a(
; ASM-LABEL: second:
; ASM: callq first
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define void @first(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
  call void @work(ptr %out, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  ret void
}

define void @second(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
  call void @work(ptr %out, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  ret void
}

; These bodies differ only in Cangjie metadata, which LLVM does not compare.
; The merge key must keep them apart.
; IR-LABEL: define void @layout_b(
; IR-NOT: @layout_a
; IR: ret void
define void @layout_a(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
  call void @work(ptr %ti, ptr addrspace(1) %this), !cj.test.layout !0
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  ret void
}

define void @layout_b(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
  call void @work(ptr %ti, ptr addrspace(1) %this), !cj.test.layout !1
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  call void @work(ptr %ti, ptr addrspace(1) %this)
  ret void
}

; MergeFunctions appends the thunk.
; IR-LABEL: define void @second(
; IR-NOT: tail call
; IR: call {{.*}}@llvm.cj.gc.statepoint{{.*}} @first,
; IR: ret void
; IR-NOT: cj-merge-key

!0 = !{!"a"}
!1 = !{!"b"}
