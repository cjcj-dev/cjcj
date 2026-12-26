; LLVM's pipeline builders add MergeFunctions themselves under
; -enable-merge-functions. In a Cangjie pipeline every such run needs the merge
; keys right before it and the thunk cleanup right after it. Otherwise functions
; with different GC layouts merge, and a thunk's tail call becomes a tail
; statepoint, which has no return sequence.
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-lto-postlink<O2>' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-thinlto-postlink<O2>' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-lto-postlink<Os>' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-thinlto-postlink<Os>' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-thinlto-postlink<O1>' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-o0' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-o1' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-o2' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-os' -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,POST --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes=cangjie-lto-prelink -S < %s | FileCheck %s \
; RUN:   --check-prefixes=IR,PRE
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-lto-postlink<O2>' -debug-pass-manager \
; RUN:   -disable-output < %s 2>&1 | FileCheck %s --check-prefix=ORDER
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-thinlto-postlink<O2>' -debug-pass-manager \
; RUN:   -disable-output < %s 2>&1 | FileCheck %s --check-prefix=ORDER
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-lto-prelink' -debug-pass-manager \
; RUN:   -disable-output < %s 2>&1 | FileCheck %s --check-prefix=ORDER
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-lto-postlink<O2>' < %s | llc -O2 -trap-unreachable \
; RUN:   | FileCheck %s --check-prefix=ASM
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -enable-merge-functions -passes='cangjie-thinlto-postlink<O2>' < %s | llc -O2 -trap-unreachable \
; RUN:   | FileCheck %s --check-prefix=ASM

target triple = "x86_64-unknown-linux-gnu"

declare void @work(ptr, ptr addrspace(1)) gc "cangjie"
declare i32 @pers(...)

; ORDER-NOT: Running pass: MergeFunctionsPass
; ORDER: Running pass: {{.*}}CJMergeKeyPass
; ORDER-NOT: Running pass
; ORDER: Running pass: MergeFunctionsPass
; ORDER-NOT: Running pass
; ORDER: Running pass: {{.*}}CJMergeKeyCleanupPass
; ORDER-NOT: Running pass: MergeFunctionsPass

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
; POST: call {{.*}}@llvm.cj.gc.statepoint{{.*}} @first,
; PRE-NEXT: {{^  }}call void @first(
; IR: ret void
; IR-NOT: cj-merge-key

!0 = !{!"a"}
!1 = !{!"b"}
