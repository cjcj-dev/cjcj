; RUN: opt -passes=cj-wasm-roots,verify -S %s | FileCheck %s

; Jump threading and loop rotation split an array access into two webs of PHIs,
; one for the array and one for its element address (base + 16, no inbounds).
; I-INB needs the array PHI in a root slot whenever the address PHI is live
; across a call.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @check(ptr addrspace(1))
declare void @collect()

; Reduced from stdx.compress.tar TarReader.readPaxData at -O2: the address on
; the header edge is itself a loop-carried PHI.
; CHECK-LABEL: define i32 @loop_carried(
; CHECK: reload:
; CHECK: store ptr addrspace(1) %arr, ptr %{{.*}}
; CHECK: call void @check(ptr addrspace(1) %arr)
; CHECK: join:
; CHECK-NEXT: %elems.join = phi ptr addrspace(1) [ %elems1, %reload ], [ %elems, %header ]
; CHECK-NEXT: %arr.join = phi ptr addrspace(1) [ %arr1, %reload ], [ %arr, %header ]
; CHECK-NOT: call
; CHECK: %[[ELEMS:.*]] = getelementptr inbounds { ptr, ptr, i32, [2 x ptr addrspace(1)] }, ptr %wasm.root.frame, i32 0, i32 3, i32 0
; CHECK-NEXT: store ptr addrspace(1) %elems.join, ptr %[[ELEMS]]
; CHECK-NEXT: %[[ARR:.*]] = getelementptr inbounds { ptr, ptr, i32, [2 x ptr addrspace(1)] }, ptr %wasm.root.frame, i32 0, i32 3, i32 1
; CHECK-NEXT: store ptr addrspace(1) %arr.join, ptr %[[ARR]]
; CHECK-NEXT: %[[N:.*]] = getelementptr inbounds nuw { ptr, ptr, i32, [2 x ptr addrspace(1)] }, ptr %wasm.root.frame, i32 0, i32 2
; CHECK-NEXT: store i32 2, ptr %[[N]]
; CHECK-NEXT: call void @collect()
define i32 @loop_carried(ptr %data, i32 %n) gc "cangjie" {
entry:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  %elems0 = getelementptr i8, ptr addrspace(1) %arr0, i32 16
  br label %header

header:
  %elems = phi ptr addrspace(1) [ %elems0, %entry ], [ %elems.join, %latch ]
  %arr = phi ptr addrspace(1) [ %arr0, %entry ], [ %arr.join, %latch ]
  %i = phi i32 [ 0, %entry ], [ %i.next, %latch ]
  %addr = getelementptr i8, ptr addrspace(1) %elems, i32 %i
  %c = load i8, ptr addrspace(1) %addr, align 1
  %again = icmp eq i8 %c, 61
  br i1 %again, label %reload, label %join

reload:
  call void @check(ptr addrspace(1) %arr)
  %arr1 = load ptr addrspace(1), ptr %data, align 4
  %elems1 = getelementptr i8, ptr addrspace(1) %arr1, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems1, %reload ], [ %elems, %header ]
  %arr.join = phi ptr addrspace(1) [ %arr1, %reload ], [ %arr, %header ]
  call void @collect()
  %i.next = add i32 %i, 1
  %more = icmp slt i32 %i.next, %n
  br i1 %more, label %latch, label %exit

latch:
  br label %header

exit:
  %last.addr = getelementptr i8, ptr addrspace(1) %elems.join, i32 %i
  %last = load i8, ptr addrspace(1) %last.addr, align 1
  %r = zext i8 %last to i32
  ret i32 %r
}

; Only the address is used after the call. The array PHI is no longer live
; there, so the pass has to publish it itself.
; CHECK-LABEL: define i8 @dead_base(
; CHECK: %arr.join = phi ptr addrspace(1) [ %arr2, %reload ], [ %arr, %first ]
; CHECK: store ptr addrspace(1) %arr.join, ptr %out
; CHECK-DAG: store ptr addrspace(1) %elems.join, ptr %{{[0-9]+}}
; CHECK-DAG: store ptr addrspace(1) %arr.join, ptr %{{[0-9]+}}
; CHECK: store i32 2, ptr %{{[0-9]+}}
; CHECK-NEXT: call void @collect()
define i8 @dead_base(i1 %c0, i1 %c1, ptr %data, ptr %out) gc "cangjie" {
entry:
  br i1 %c0, label %left, label %right

left:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  %elems0 = getelementptr i8, ptr addrspace(1) %arr0, i32 16
  br label %first

right:
  %arr1 = load ptr addrspace(1), ptr %out, align 4
  %elems1 = getelementptr i8, ptr addrspace(1) %arr1, i32 16
  br label %first

first:
  %elems = phi ptr addrspace(1) [ %elems0, %left ], [ %elems1, %right ]
  %arr = phi ptr addrspace(1) [ %arr0, %left ], [ %arr1, %right ]
  br i1 %c1, label %reload, label %join

reload:
  %arr2 = load ptr addrspace(1), ptr %data, align 4
  %elems2 = getelementptr i8, ptr addrspace(1) %arr2, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems2, %reload ], [ %elems, %first ]
  %arr.join = phi ptr addrspace(1) [ %arr2, %reload ], [ %arr, %first ]
  store ptr addrspace(1) %arr.join, ptr %out, align 4
  call void @collect()
  %v = load i8, ptr addrspace(1) %elems.join, align 1
  ret i8 %v
}

; The address may be derived again from the array PHI instead of a reload.
; CHECK-LABEL: define i8 @derived_from_base_phi(
; CHECK: %arr.join = phi ptr addrspace(1)
; CHECK-DAG: store ptr addrspace(1) %elems.join, ptr %{{[0-9]+}}
; CHECK-DAG: store ptr addrspace(1) %arr.join, ptr %{{[0-9]+}}
; CHECK: store i32 2, ptr %{{[0-9]+}}
; CHECK-NEXT: call void @collect()
define i8 @derived_from_base_phi(i1 %c0, i1 %c1, ptr %data, ptr %out) gc "cangjie" {
entry:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  br i1 %c0, label %left, label %first

left:
  %arr1 = load ptr addrspace(1), ptr %out, align 4
  br label %first

first:
  %arr = phi ptr addrspace(1) [ %arr0, %entry ], [ %arr1, %left ]
  br i1 %c1, label %reload, label %keep

reload:
  %arr2 = load ptr addrspace(1), ptr %data, align 4
  %elems2 = getelementptr i8, ptr addrspace(1) %arr2, i32 16
  br label %join

keep:
  %elems = getelementptr i8, ptr addrspace(1) %arr, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems2, %reload ], [ %elems, %keep ]
  %arr.join = phi ptr addrspace(1) [ %arr2, %reload ], [ %arr, %keep ]
  store ptr addrspace(1) %arr.join, ptr %out, align 4
  call void @collect()
  %v = load i8, ptr addrspace(1) %elems.join, align 1
  ret i8 %v
}
