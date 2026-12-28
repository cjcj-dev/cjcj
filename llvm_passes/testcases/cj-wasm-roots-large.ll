; RUN: awk '/^  ; EXPAND/ { for (i=0;i<4096;i++) print "  br label %bb" i "\nbb" i ":" } { print }' %s | \
; RUN:   opt -passes=cj-wasm-roots,verify -S | FileCheck %s

; One wide publication and 4096 pass-through blocks exceed the old 2^21
; block/slot budget. All later sites have at most two live roots.
target datalayout = "e-m:e-p:32:32-i64:64-n32:64-S128-ni:1"
target triple = "wasm32-unknown-wasi"

declare void @wide([512 x ptr addrspace(1)])
declare void @collect()
declare ptr addrspace(1) @next(ptr addrspace(1))

; CHECK-LABEL: @large(
; CHECK: store i32 513, ptr
; CHECK-NEXT: call void @wide(
; CHECK: store i32 1, ptr
; CHECK-NEXT: call void @collect()
; CHECK: join:
; CHECK-NEXT: call void @collect()
; CHECK-NEXT: br label %loop
; The backedge changes the count and %cur denotes a fresh object on each trip.
; Slot zero still holds %a on both paths.
; CHECK: loop:
; CHECK-NEXT: %cur = phi
; CHECK-NOT: store ptr addrspace(1) %a
; CHECK: store ptr addrspace(1) %cur,
; CHECK: store i32 2,
; CHECK-NEXT: %n = call ptr addrspace(1) @next(
; CHECK: exit:
; CHECK-NOT: store ptr addrspace(1)
; CHECK: store i32 1,
; CHECK-NEXT: call void @collect()
define void @large(ptr addrspace(1) %a, [512 x ptr addrspace(1)] %many, i1 %c) {
entry:
  call void @wide([512 x ptr addrspace(1)] %many)
  call void @collect()
  ; EXPAND
  br i1 %c, label %left, label %join
left:
  call void @collect()
  br label %join
join:
  call void @collect()
  br label %loop
loop:
  %cur = phi ptr addrspace(1) [ %a, %join ], [ %n, %loop ]
  %n = call ptr addrspace(1) @next(ptr addrspace(1) %cur)
  br i1 %c, label %loop, label %exit
exit:
  call void @collect()
  store i8 0, ptr addrspace(1) %a
  ret void
}
