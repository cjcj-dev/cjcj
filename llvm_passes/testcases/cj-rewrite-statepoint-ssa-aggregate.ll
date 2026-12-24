; RUN: opt -passes=cj-rewrite-statepoint,verify -S %s | FileCheck %s
; RUN: opt -passes=cj-rewrite-statepoint -S %s | llc -o /dev/null
; gc.relocate cannot update an aggregate. Its reference leaves must cross the
; call as scalars, and later uses must see the relocated ones.
target triple = "x86_64-unknown-linux-gnu"

declare void @may_gc() gc "cangjie"
declare { ptr addrspace(1), i32 } @make() gc "cangjie"
declare void @native_fn({ ptr addrspace(1), i64 })
declare void @CJ_MCC_ReleaseRawData({ ptr addrspace(1), i32 })
declare void @native_arr([2 x ptr addrspace(1)])
declare i32 @personality(...)

; CHECK-LABEL: @struct_argument(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i32 } %s, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: insertvalue { ptr addrspace(1), i32 } poison, ptr addrspace(1) [[R]], 0
; CHECK: ret { ptr addrspace(1), i32 }
define { ptr addrspace(1), i32 } @struct_argument({ ptr addrspace(1), i32 } %s) gc "cangjie" {
  call void @may_gc()
  ret { ptr addrspace(1), i32 } %s
}

; CHECK-LABEL: @array_argument(
; CHECK: [[P:%.*]] = extractvalue [2 x ptr addrspace(1)] %s, 1
; CHECK: @llvm.cj.gc.statepoint{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: ret ptr addrspace(1) [[R]]
define ptr addrspace(1) @array_argument([2 x ptr addrspace(1)] %s) gc "cangjie" {
  call void @may_gc()
  %r = extractvalue [2 x ptr addrspace(1)] %s, 1
  ret ptr addrspace(1) %r
}

; An inserted scalar is carried directly, which keeps its base pointer.
; CHECK-LABEL: @inserted(
; CHECK: @llvm.cj.gc.statepoint{{.*}}"gc-live"(ptr addrspace(1) %p)
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: insertvalue { [1 x ptr addrspace(1)], i32 } poison, ptr addrspace(1) [[R]], 0, 0
define { [1 x ptr addrspace(1)], i32 } @inserted(ptr addrspace(1) %p) gc "cangjie" {
  %a = insertvalue { [1 x ptr addrspace(1)], i32 } poison, ptr addrspace(1) %p, 0, 0
  %b = insertvalue { [1 x ptr addrspace(1)], i32 } %a, i32 1, 1
  call void @may_gc()
  ret { [1 x ptr addrspace(1)], i32 } %b
}

; CHECK-LABEL: @loop_phi(
; CHECK: loop:
; CHECK: phi { ptr addrspace(1), i32 }
; CHECK: @llvm.cj.gc.statepoint{{.*}}"gc-live"(ptr addrspace(1)
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: insertvalue { ptr addrspace(1), i32 } poison, ptr addrspace(1) [[R]], 0
define { ptr addrspace(1), i32 } @loop_phi({ ptr addrspace(1), i32 } %s, i1 %c) gc "cangjie" {
entry:
  br label %loop
loop:
  %v = phi { ptr addrspace(1), i32 } [ %s, %entry ], [ %v, %loop ]
  call void @may_gc()
  br i1 %c, label %loop, label %exit
exit:
  ret { ptr addrspace(1), i32 } %v
}

; CHECK-LABEL: @invoke_result(
; CHECK: @llvm.cj.gc.statepoint{{.*}}@make
; CHECK: extractvalue { ptr addrspace(1), i32 } {{.*}}, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@may_gc{{.*}}"gc-live"(ptr addrspace(1)
; CHECK: @llvm.cj.gc.relocate
define { ptr addrspace(1), i32 } @invoke_result(i1 %c) gc "cangjie" personality ptr @personality {
entry:
  %v = invoke { ptr addrspace(1), i32 } @make() to label %ok unwind label %bad
ok:
  call void @may_gc()
  ret { ptr addrspace(1), i32 } %v
bad:
  %lp = landingpad token cleanup
  unreachable
}

; Without a later use nothing needs to cross the call.
; CHECK-LABEL: @dead_after_call(
; CHECK-NOT: "gc-live"
; CHECK: ret i32
define i32 @dead_after_call({ ptr addrspace(1), i32 } %s) gc "cangjie" {
  %r = extractvalue { ptr addrspace(1), i32 } %s, 1
  call void @may_gc()
  ret i32 %r
}

; Non-Cangjie calls cannot relocate GC pointer arguments themselves, so the
; scalar GC pointer leaves of aggregate arguments must be recorded in gc-live.
; CHECK-LABEL: @native_struct_call(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@native_fn{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: @llvm.cj.gc.relocate
; CHECK: ret void
define void @native_struct_call({ ptr addrspace(1), i64 } %s) gc "cangjie" {
  call void @native_fn({ ptr addrspace(1), i64 } %s)
  ret void
}

; CHECK-LABEL: @indirect_struct_call(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}%fp{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: @llvm.cj.gc.relocate
; CHECK: ret void
define void @indirect_struct_call(ptr %fp, { ptr addrspace(1), i64 } %s) gc "cangjie" {
  call void %fp({ ptr addrspace(1), i64 } %s)
  ret void
}

; Matches the runtime pattern from cj-wasm-lower-addrspace.ll.
; CHECK-LABEL: @release_raw_data_call(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i32 } %raw, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@CJ_MCC_ReleaseRawData{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: ret void
define void @release_raw_data_call({ ptr addrspace(1), i32 } %raw) gc "cangjie" {
  call void @CJ_MCC_ReleaseRawData({ ptr addrspace(1), i32 } %raw)
  ret void
}

; CHECK-LABEL: @native_array_call(
; CHECK: [[P0:%.*]] = extractvalue [2 x ptr addrspace(1)] %a, 0
; CHECK: [[P1:%.*]] = extractvalue [2 x ptr addrspace(1)] %a, 1
; CHECK: @llvm.cj.gc.statepoint{{.*}}@native_arr{{.*}}"gc-live"(ptr addrspace(1) [[P0]], ptr addrspace(1) [[P1]])
; CHECK: ret void
define void @native_array_call([2 x ptr addrspace(1)] %a) gc "cangjie" {
  call void @native_arr([2 x ptr addrspace(1)] %a)
  ret void
}

; Reuses the already-extracted leaf when the aggregate also crosses the call.
; CHECK-LABEL: @native_struct_call_and_ret(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK-NOT: extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@native_fn{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: insertvalue { ptr addrspace(1), i64 } poison, ptr addrspace(1) [[R]], 0
; CHECK: ret { ptr addrspace(1), i64 }
define { ptr addrspace(1), i64 } @native_struct_call_and_ret({ ptr addrspace(1), i64 } %s) gc "cangjie" {
  call void @native_fn({ ptr addrspace(1), i64 } %s)
  ret { ptr addrspace(1), i64 } %s
}

; CHECK-LABEL: @native_struct_invoke(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK: invoke token {{.*}}@llvm.cj.gc.statepoint{{.*}}@native_fn{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: ret void
define void @native_struct_invoke({ ptr addrspace(1), i64 } %s) gc "cangjie" personality ptr @personality {
entry:
  invoke void @native_fn({ ptr addrspace(1), i64 } %s) to label %ok unwind label %bad
ok:
  ret void
bad:
  %lp = landingpad token cleanup
  unreachable
}

; Derived pointer inserted into a struct passed to a native call keeps its base.
; CHECK-LABEL: @derived_inserted_native(
; CHECK-NOT: extractvalue
; CHECK: @llvm.cj.gc.statepoint{{.*}}@native_fn{{.*}}"gc-live"(ptr addrspace(1) %base)
; CHECK: ret void
define void @derived_inserted_native(ptr addrspace(1) %base) gc "cangjie" {
  %derived = getelementptr i8, ptr addrspace(1) %base, i64 16
  %a = insertvalue { ptr addrspace(1), i64 } poison, ptr addrspace(1) %derived, 0
  %b = insertvalue { ptr addrspace(1), i64 } %a, i64 42, 1
  call void @native_fn({ ptr addrspace(1), i64 } %b)
  ret void
}

; An aggregate crossing an earlier safepoint passes the relocated leaf to the
; native call's gc-live without re-extracting.
; CHECK-LABEL: @cross_then_native(
; CHECK: [[P:%.*]] = extractvalue { ptr addrspace(1), i64 } %s, 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@may_gc{{.*}}"gc-live"(ptr addrspace(1) [[P]])
; CHECK: [[R:%.*]] = call {{.*}}@llvm.cj.gc.relocate
; CHECK: insertvalue { ptr addrspace(1), i64 } poison, ptr addrspace(1) [[R]], 0
; CHECK: @llvm.cj.gc.statepoint{{.*}}@native_fn{{.*}}"gc-live"(ptr addrspace(1) [[R]])
; CHECK: ret void
define void @cross_then_native({ ptr addrspace(1), i64 } %s) gc "cangjie" {
  call void @may_gc()
  call void @native_fn({ ptr addrspace(1), i64 } %s)
  ret void
}
