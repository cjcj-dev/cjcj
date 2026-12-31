; RUN: opt -passes='function(cj-object-reuse-opt),verify' -S %s | FileCheck %s

@ti = constant { ptr, i8, i8, i16, i32 } { ptr null, i8 0, i8 0, i16 0, i32 8 } #0
attributes #0 = { "NotModifiableClass" }

declare void @"C<init>"(ptr addrspace(1) captures(none), ptr) memory(argmem: write)

; The last read in RPO precedes the second constructor, but the next
; iteration reads the first object again.
define i64 @loop_carried(i1 %again) gc "cangjie" {
; CHECK-LABEL: @loop_carried(
; CHECK: call void @"C<init>"(ptr addrspace(1) %a,
; CHECK: %v = load i64, ptr addrspace(1) %a
; CHECK: call void @"C<init>"(ptr addrspace(1) %b,
entry:
  %x = alloca i64
  %y = alloca i64
  %a = addrspacecast ptr %x to ptr addrspace(1)
  %b = addrspacecast ptr %y to ptr addrspace(1)
  call void @"C<init>"(ptr addrspace(1) %a, ptr @ti)
  br label %loop
loop:
  %v = load i64, ptr addrspace(1) %a
  call void @"C<init>"(ptr addrspace(1) %b, ptr @ti)
  %w = load i64, ptr addrspace(1) %b
  br i1 %again, label %loop, label %exit
exit:
  %r = add i64 %v, %w
  ret i64 %r
}

; A write-only object still conflicts with a live object.
define i64 @write_only() gc "cangjie" {
; CHECK-LABEL: @write_only(
; CHECK: call void @"C<init>"(ptr addrspace(1) %a,
; CHECK: call void @"C<init>"(ptr addrspace(1) %b,
; CHECK: store i64 7, ptr addrspace(1) %a
; CHECK: load i64, ptr addrspace(1) %b
  %x = alloca i64
  %y = alloca i64
  %a = addrspacecast ptr %x to ptr addrspace(1)
  %b = addrspacecast ptr %y to ptr addrspace(1)
  call void @"C<init>"(ptr addrspace(1) %a, ptr @ti)
  call void @"C<init>"(ptr addrspace(1) %b, ptr @ti)
  store i64 7, ptr addrspace(1) %a
  %v = load i64, ptr addrspace(1) %b
  ret i64 %v
}

; A constructor that only writes still occupies its instruction index.
define i64 @constructor_only() gc "cangjie" {
; CHECK-LABEL: @constructor_only(
; CHECK: call void @"C<init>"(ptr addrspace(1) %a,
; CHECK: call void @"C<init>"(ptr addrspace(1) %b,
; CHECK: load i64, ptr addrspace(1) %a
  %x = alloca i64
  %y = alloca i64
  %a = addrspacecast ptr %x to ptr addrspace(1)
  %b = addrspacecast ptr %y to ptr addrspace(1)
  call void @"C<init>"(ptr addrspace(1) %a, ptr @ti)
  call void @"C<init>"(ptr addrspace(1) %b, ptr @ti)
  %v = load i64, ptr addrspace(1) %a
  ret i64 %v
}

; The padded object cannot share %a. When it becomes a second candidate
; replacer, both later receivers have already been assigned to %a.
; The last block appears before its dominator in the input.
define i64 @disjoint() gc "cangjie" {
; CHECK-LABEL: @disjoint(
; CHECK: call void @"C<init>"(ptr addrspace(1) %a,
; CHECK: call void @"C<init>"(ptr addrspace(1) %padded,
; CHECK-COUNT-2: call void @"C<init>"(ptr addrspace(1) %a,
entry:
  %pad = alloca { i8, i32 }
  %padded = addrspacecast ptr %pad to ptr addrspace(1)
  %x = alloca i64
  %y = alloca i64
  %z = alloca i64
  %a = addrspacecast ptr %x to ptr addrspace(1)
  %b = addrspacecast ptr %y to ptr addrspace(1)
  %c = addrspacecast ptr %z to ptr addrspace(1)
  call void @"C<init>"(ptr addrspace(1) %a, ptr @ti)
  %first = load i64, ptr addrspace(1) %a
  call void @"C<init>"(ptr addrspace(1) %padded, ptr @ti)
  br label %middle
last:
  call void @"C<init>"(ptr addrspace(1) %c, ptr @ti)
  %third = load i64, ptr addrspace(1) %c
  %sum = add i64 %partial, %third
  ret i64 %sum
middle:
  call void @"C<init>"(ptr addrspace(1) %b, ptr @ti)
  %second = load i64, ptr addrspace(1) %b
  %partial = add i64 %first, %second
  br label %last
}
