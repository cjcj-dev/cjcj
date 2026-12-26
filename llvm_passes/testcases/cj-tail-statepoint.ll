; Lowering a statepoint as a tail call drops the caller's return sequence, so no
; statepoint may be a tail call, whatever the source call was.
; RUN: split-file %s %t
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-merge-key-cleanup -S %t/cleanup.ll \
; RUN:   | FileCheck %t/cleanup.ll --implicit-check-not=cj-merge-key
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-rewrite-statepoint -S %t/rewrite.ll \
; RUN:   | FileCheck %t/rewrite.ll --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-rewrite-statepoint %t/rewrite.ll | llc -O2 -trap-unreachable \
; RUN:   | FileCheck %t/rewrite.ll --check-prefix=ASM
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes='cj-merge-key,mergefunc,cj-merge-key-cleanup' -S %t/swift.ll \
; RUN:   | FileCheck %t/swift.ll --check-prefix=THUNK
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes='cj-merge-key,mergefunc,cj-merge-key-cleanup,cj-rewrite-statepoint' \
; RUN:   -S %t/swift.ll | FileCheck %t/swift.ll --check-prefix=SP --implicit-check-not='{{(^|[^o])tail call .*statepoint}}'

;--- cleanup.ll
; A call with a merge key is a thunk's forwarding call. The cleanup must finish
; every shape of it before it removes the key.
define swifttailcc void @swift_body(ptr addrspace(1) %x) #0 gc "cangjie" !cj.param.layouts !0 {
  ret void
}

define void @body(ptr addrspace(1) %x) #0 gc "cangjie" !cj.param.layouts !0 {
  ret void
}

; CHECK-LABEL: define swifttailcc void @musttail_thunk(
; CHECK-SAME: !cj.param.layouts [[LAYOUTS:![0-9]+]]
; CHECK-NEXT: {{^  }}call swifttailcc void @swift_body(ptr addrspace(1) %x), !cj.param.layouts [[LAYOUTS]]
define swifttailcc void @musttail_thunk(ptr addrspace(1) %x) #0 gc "cangjie" {
  musttail call swifttailcc void @swift_body(ptr addrspace(1) %x) #0
  ret void
}

; CHECK-LABEL: define void @bitcast_thunk(
; CHECK-SAME: !cj.param.layouts [[LAYOUTS]]
; CHECK: {{^  }}call void %fp(ptr addrspace(1) %x), !cj.param.layouts [[LAYOUTS]]
define void @bitcast_thunk(ptr addrspace(1) %x) #0 gc "cangjie" {
  %fp = bitcast ptr @body to ptr
  tail call void %fp(ptr addrspace(1) %x) #0
  ret void
}

; CHECK-LABEL: define void @indirect_thunk(
; CHECK-NEXT: {{^  }}call void %fp(ptr addrspace(1) %x)
define void @indirect_thunk(ptr %fp, ptr addrspace(1) %x) #0 gc "cangjie" {
  tail call void %fp(ptr addrspace(1) %x) #0
  ret void
}

; CHECK-LABEL: define void @notail_thunk(
; CHECK-NEXT: notail call void @body(
define void @notail_thunk(ptr addrspace(1) %x) #0 gc "cangjie" {
  notail call void @body(ptr addrspace(1) %x) #0
  ret void
}

; Calls without a key are not thunk calls.
; CHECK-LABEL: define void @plain(
; CHECK-NEXT: tail call void @body(
define void @plain(ptr addrspace(1) %x) #0 gc "cangjie" {
  tail call void @body(ptr addrspace(1) %x)
  ret void
}

attributes #0 = { "cj-merge-key"="" }
!0 = !{!"layout"}

;--- rewrite.ll
target triple = "x86_64-unknown-linux-gnu"

declare void @callee(ptr addrspace(1)) gc "cangjie"
declare i64 @value(ptr addrspace(1)) gc "cangjie"
declare swifttailcc void @swift_callee(ptr addrspace(1)) gc "cangjie"
declare swifttailcc i64 @swift_value(ptr addrspace(1)) gc "cangjie"

; CHECK-LABEL: define void @direct(
; CHECK: = call token {{.*}}@llvm.cj.gc.statepoint{{.*}} @callee,
; ASM-LABEL: direct:
; ASM: callq callee
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define void @direct(ptr addrspace(1) %x) gc "cangjie" {
  tail call void @callee(ptr addrspace(1) %x)
  ret void
}

; CHECK-LABEL: define i64 @direct_value(
; CHECK: = call token {{.*}}@llvm.cj.gc.statepoint{{.*}} @value,
; ASM-LABEL: direct_value:
; ASM: callq value
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define i64 @direct_value(ptr addrspace(1) %x) gc "cangjie" {
  %v = tail call i64 @value(ptr addrspace(1) %x)
  ret i64 %v
}

; CHECK-LABEL: define void @indirect(
; CHECK: = call token {{.*}}@llvm.cj.gc.statepoint{{.*}} %fp,
; ASM-LABEL: indirect:
; ASM: callq *%
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define void @indirect(ptr %fp, ptr addrspace(1) %x) gc "cangjie" {
  tail call void %fp(ptr addrspace(1) %x)
  ret void
}

; CHECK-LABEL: define swifttailcc void @must(
; CHECK: = call swifttailcc token {{.*}}@llvm.cj.gc.statepoint{{.*}} @swift_callee,
; ASM-LABEL: must:
; ASM: callq swift_callee
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define swifttailcc void @must(ptr addrspace(1) %x) gc "cangjie" {
  musttail call swifttailcc void @swift_callee(ptr addrspace(1) %x)
  ret void
}

; CHECK-LABEL: define swifttailcc i64 @must_value(
; CHECK: = call swifttailcc token {{.*}}@llvm.cj.gc.statepoint{{.*}} @swift_value,
; ASM-LABEL: must_value:
; ASM: callq swift_value
; ASM-NOT: {{int3|ud2}}
; ASM: retq
define swifttailcc i64 @must_value(ptr addrspace(1) %x) gc "cangjie" {
  %v = musttail call swifttailcc i64 @swift_value(ptr addrspace(1) %x)
  ret i64 %v
}

; CHECK-LABEL: define void @no(
; CHECK: = notail call token {{.*}}@llvm.cj.gc.statepoint{{.*}} @callee,
define void @no(ptr addrspace(1) %x) gc "cangjie" {
  notail call void @callee(ptr addrspace(1) %x)
  ret void
}

;--- swift.ll
; MergeFunctions writes a musttail thunk for swifttailcc functions.
declare void @work(ptr, ptr addrspace(1)) gc "cangjie"
declare i32 @pers(...)

; THUNK-LABEL: define swifttailcc void @swift_second(
; THUNK-NEXT: {{^  }}call swifttailcc void @swift_first(
; THUNK-NEXT: ret void
; SP-LABEL: define swifttailcc void @swift_second(
; SP: = call swifttailcc token {{.*}}@llvm.cj.gc.statepoint{{.*}} @swift_first,
; SP: ret void
define swifttailcc void @swift_first(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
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

define swifttailcc void @swift_second(ptr %out, ptr addrspace(1) %this, ptr %ti) noinline gc "cangjie" personality ptr @pers {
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
