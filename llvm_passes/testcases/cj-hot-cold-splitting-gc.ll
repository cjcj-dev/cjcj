; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=hotcoldsplit -hot-cold-static-analysis -hotcoldsplit-threshold=0 -S < %s | FileCheck %s --check-prefix=EXTRACT
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes='cangjie-o2' -debug-pass-manager -disable-output < %s 2>&1 | \
; RUN:   FileCheck %s --check-prefix=PIPE

target triple = "x86_64-unknown-linux-gnu"

declare void @native_call(ptr addrspace(1))
declare void @managed_call(ptr addrspace(1)) gc "cangjie"
declare i32 @pers(...)

; A plain function proves that the test really forces LLVM's cold extraction.
; EXTRACT-LABEL: define void @plain_split(
; EXTRACT: call void @plain_split.cold.1(ptr addrspace(1)
define void @plain_split(ptr addrspace(1) %root, i1 %is_cold) {
entry:
  br i1 %is_cold, label %cold, label %hot, !prof !0

hot:
  ret void

cold:
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  call void @native_call(ptr addrspace(1) %root)
  ret void
}

; CodeExtractor rejects a Cangjie GC source function. This cold branch carries
; both a managed call and an address-space-1 root, so it must stay in the
; original function rather than becoming a helper without GC metadata.
; EXTRACT-LABEL: define void @cangjie_split(
; EXTRACT-SAME: gc "cangjie" personality ptr @pers
; EXTRACT-NOT: @cangjie_split.cold
; EXTRACT: call void @managed_call(ptr addrspace(1)
define void @cangjie_split(ptr addrspace(1) %root, i1 %is_cold) gc "cangjie" personality ptr @pers {
entry:
  br i1 %is_cold, label %cold, label %hot, !prof !0

hot:
  ret void

cold:
  call void @managed_call(ptr addrspace(1) %root)
  call void @managed_call(ptr addrspace(1) %root)
  call void @managed_call(ptr addrspace(1) %root)
  call void @managed_call(ptr addrspace(1) %root)
  ret void
}

; EXTRACT-LABEL: define internal void @plain_split.cold.1(
; EXTRACT-NOT: gc "cangjie"
; EXTRACT: call void @native_call(ptr addrspace(1)

; PIPE-NOT: Running pass: HotColdSplittingPass
; PIPE: Running pass: MergeFunctionsPass

!0 = !{!"branch_weights", i32 1, i32 1000}
