; RUN: opt < %s -S -passes='function(insert-cj-tbaa),verify' | FileCheck %s

; A primitive alloca accessed through a GEP that does not address the whole
; object is marked with Offset = -1 and must not get primitive TBAA. With
; 32-bit pointers that marker is 0xFFFFFFFF, not a 64-bit -1.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

define i32 @whole_object() gc "cangjie" {
; CHECK-LABEL: define i32 @whole_object(
; CHECK:         load i32, ptr %s, align 4, !tbaa !{{[0-9]+}}
  %s = alloca i32, align 4
  %v = load i32, ptr %s, align 4
  ret i32 %v
}

define i32 @nonzero_offset() gc "cangjie" {
; CHECK-LABEL: define i32 @nonzero_offset(
; CHECK:         load i32, ptr %p, align 1
; CHECK-NOT:     !tbaa
; CHECK:         ret i32
  %s = alloca i32, align 4
  %p = getelementptr i8, ptr %s, i32 1
  %v = load i32, ptr %p, align 1
  ret i32 %v
}

define i32 @variable_offset(i32 %i) gc "cangjie" {
; CHECK-LABEL: define i32 @variable_offset(
; CHECK:         load i32, ptr %p, align 4
; CHECK-NOT:     !tbaa
; CHECK:         ret i32
  %s = alloca i32, align 4
  %p = getelementptr i32, ptr %s, i32 %i
  %v = load i32, ptr %p, align 4
  ret i32 %v
}
