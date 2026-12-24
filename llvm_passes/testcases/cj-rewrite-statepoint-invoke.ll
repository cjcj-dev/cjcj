; RUN: opt -passes=cj-rewrite-statepoint,verify -S < %s | FileCheck %s

%record = type { i64, ptr addrspace(1) }

declare void @g() #0 gc "cangjie"

define %record @foo1(%record %arg) #0 gc "cangjie" personality i32 8  {
; CHECK-LABEL: @foo1(
; CHECK-NEXT:  entry:
; CHECK-NEXT:    [[LEN:%.*]] = extractvalue %record %arg, 0
; CHECK-NEXT:    [[REF:%.*]] = extractvalue %record %arg, 1
; CHECK-NEXT:    [[TOKEN:%.*]] = invoke token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @g, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) [[REF]]) ]
; CHECK-NEXT:    to label [[NORMAL_DEST:%.*]] unwind label [[UNWIND_DEST:%.*]]
; CHECK:       normal_dest:
; CHECK-NEXT:    [[REF_RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOKEN]], i32 0, i32 0)
; CHECK-NEXT:    [[PARTIAL:%.*]] = insertvalue %record poison, i64 [[LEN]], 0
; CHECK-NEXT:    [[WHOLE:%.*]] = insertvalue %record [[PARTIAL]], ptr addrspace(1) [[REF_RELOC]], 1
; CHECK-NEXT:    ret %record [[WHOLE]]
; CHECK:       unwind_dest:
; CHECK-NEXT:    [[LPAD:%.*]] = landingpad token
; CHECK-NEXT:    cleanup
; CHECK-NEXT:    {{%.*}} = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[LPAD]], i32 0, i32 0)
; CHECK-NEXT:    resume token undef
;
entry:
  invoke void @g() to label %normal_dest unwind label %unwind_dest

normal_dest:
  ret %record %arg

unwind_dest:
  %lpad = landingpad token cleanup
  resume token undef
}

define ptr addrspace(1) @foo2(ptr addrspace(1) %arg1, ptr addrspace(1) %arg0) #0 gc "cangjie" personality i32 8  {
; CHECK-LABEL: @foo2(
; CHECK-NEXT:  entry:
; CHECK-NEXT:    [[TOKEN:%.*]] = invoke token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void ()) @g, i32 0, i32 0) [ "gc-live"(ptr addrspace(1) [[ARG1:%.*]], ptr addrspace(1) [[ARG0:%.*]]) ]
; CHECK-NEXT:    to label [[NORMAL_DEST:%.*]] unwind label [[UNWIND_DEST:%.*]]
; CHECK:       normal_dest:
; CHECK-NEXT:    [[ARG1_RELOC1:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOKEN]], i32 1, i32 0)
; CHECK-NEXT:    [[ARG0_RELOC2:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOKEN]], i32 1, i32 1)
; CHECK-NEXT:    ret ptr addrspace(1) [[ARG1_RELOC1]]
; CHECK:       unwind_dest:
; CHECK-NEXT:    [[LPAD:%.*]] = landingpad token
; CHECK-NEXT:    cleanup
; CHECK-NEXT:    [[ARG1_RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[LPAD]], i32 1, i32 0)
; CHECK-NEXT:    [[ARG0_RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[LPAD]], i32 1, i32 1)
; CHECK-NEXT:    resume token undef
;
entry:
  invoke void @g() to label %normal_dest unwind label %unwind_dest

normal_dest:
  ret ptr addrspace(1) %arg1
unwind_dest:
  %lpad = landingpad token cleanup
  resume token undef
}

attributes #0 = { "record_mut" }
