; RUN: opt < %s -S -passes='function(insert-cj-tbaa),verify' | FileCheck %s

; With 32-bit pointers the -1 "no sub-offset" marker must be built as a signed
; value: APInt(32, -1) asserts because the implicit uint64_t does not fit.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%ArrayBase = type { ptr, i32 }
%ArrayLayout.Int64 = type { %ArrayBase, [0 x i64] }
%record.R = type { i32, i64 }
%ArrayLayout.R = type { %ArrayBase, [0 x %record.R] }

; Three indices into a primitive array: no sub-offset.
define i64 @primitive_element(ptr %a, i32 %i) gc "cangjie" {
; CHECK-LABEL: define i64 @primitive_element(
; CHECK:         load i64, ptr %p, align 8, !tbaa [[PRIM:![0-9]+]]
  %p = getelementptr inbounds %ArrayLayout.Int64, ptr %a, i32 0, i32 1, i32 %i
  %v = load i64, ptr %p, align 8
  ret i64 %v
}

; Three indices into a record array: sub-offset 0.
define i32 @record_first_field(ptr %a, i32 %i) gc "cangjie" {
; CHECK-LABEL: define i32 @record_first_field(
; CHECK:         load i32, ptr %p, align 8, !tbaa [[FIRST:![0-9]+]]
  %p = getelementptr inbounds %ArrayLayout.R, ptr %a, i32 0, i32 1, i32 %i
  %v = load i32, ptr %p, align 8
  ret i32 %v
}

; Four indices: the sub-offset is the offset of the record field.
define void @record_second_field(ptr %a, i32 %i, i64 %v) gc "cangjie" {
; CHECK-LABEL: define void @record_second_field(
; CHECK:         store i64 %v, ptr %p, align 8, !tbaa [[SECOND:![0-9]+]]
  %p = getelementptr inbounds %ArrayLayout.R, ptr %a, i32 0, i32 1, i32 %i, i32 1
  store i64 %v, ptr %p, align 8
  ret void
}

; CHECK-DAG: [[PRIM]] = !{[[PRIMTY:![0-9]+]], [[I64:![0-9]+]], i64 8}
; CHECK-DAG: [[PRIMTY]] = !{!"ArrayLayout.Int64", {{.*}}}
; CHECK-DAG: [[I64]] = !{!"i64", {{.*}}}
; CHECK-DAG: [[FIRST]] = !{[[RECTY:![0-9]+]], [[I32:![0-9]+]], i64 8}
; CHECK-DAG: [[RECTY]] = !{!"ArrayLayout.R", {{.*}}}
; CHECK-DAG: [[I32]] = !{!"i32", {{.*}}}
; CHECK-DAG: [[SECOND]] = !{[[RECTY]], [[I64]], i64 16}
