; RUN: not opt -passes=cj-wasm-roots -disable-output %s 2>&1 | FileCheck %s

; I-INB must fail closed when a PHI of non-inbounds or inttoptr addresses has no
; base PHI that names the same object on every edge.

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @collect()
declare void @use(ptr addrspace(1))

; CHECK: unsupported WASI root publication in other_object_on_join_edge: merged derived reference elems.join has a non-inbounds or inttoptr incoming whose base is not live (I-INB)
; CHECK: unsupported WASI root publication in other_object_on_entry_edge: merged derived reference elems{{(.join)?}} has a non-inbounds or inttoptr incoming whose base is not live (I-INB)
; CHECK: unsupported WASI root publication in stale_base_on_backedge: merged derived reference elems{{(.join)?}} has a non-inbounds or inttoptr incoming whose base is not live (I-INB)
; CHECK: unsupported WASI root publication in unknown_inttoptr: merged derived reference p has a non-inbounds or inttoptr incoming whose base is not live (I-INB)
; CHECK-NOT: unsupported WASI root publication

; The candidate base PHI selects an unrelated object next to the inner PHI.
define i8 @other_object_on_join_edge(ptr %data, ptr addrspace(1) %other, i32 %n) gc "cangjie" {
entry:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  %elems0 = getelementptr i8, ptr addrspace(1) %arr0, i32 16
  br label %header

header:
  %elems = phi ptr addrspace(1) [ %elems0, %entry ], [ %elems.join, %join ]
  %arr = phi ptr addrspace(1) [ %arr0, %entry ], [ %arr.join, %join ]
  %i = phi i32 [ 0, %entry ], [ %i.next, %join ]
  %c = load i8, ptr addrspace(1) %elems, align 1
  %again = icmp eq i8 %c, 61
  br i1 %again, label %reload, label %join

reload:
  %arr1 = load ptr addrspace(1), ptr %data, align 4
  %elems1 = getelementptr i8, ptr addrspace(1) %arr1, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems1, %reload ], [ %elems, %header ]
  %arr.join = phi ptr addrspace(1) [ %arr1, %reload ], [ %other, %header ]
  call void @collect()
  %i.next = add i32 %i, 1
  %more = icmp slt i32 %i.next, %n
  br i1 %more, label %header, label %exit

exit:
  %v = load i8, ptr addrspace(1) %elems.join, align 1
  call void @use(ptr addrspace(1) %arr)
  ret i8 %v
}

; Every edge of the join matches. The mismatch is one hop away, on the entry
; edge of the loop header.
define i8 @other_object_on_entry_edge(ptr %data, ptr addrspace(1) %other, i32 %n) gc "cangjie" {
entry:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  %elems0 = getelementptr i8, ptr addrspace(1) %arr0, i32 16
  br label %header

header:
  %elems = phi ptr addrspace(1) [ %elems0, %entry ], [ %elems.join, %join ]
  %arr = phi ptr addrspace(1) [ %other, %entry ], [ %arr.join, %join ]
  %i = phi i32 [ 0, %entry ], [ %i.next, %join ]
  %c = load i8, ptr addrspace(1) %elems, align 1
  %again = icmp eq i8 %c, 61
  br i1 %again, label %reload, label %join

reload:
  %arr1 = load ptr addrspace(1), ptr %data, align 4
  %elems1 = getelementptr i8, ptr addrspace(1) %arr1, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems1, %reload ], [ %elems, %header ]
  %arr.join = phi ptr addrspace(1) [ %arr1, %reload ], [ %arr, %header ]
  call void @collect()
  %i.next = add i32 %i, 1
  %more = icmp slt i32 %i.next, %n
  br i1 %more, label %header, label %exit

exit:
  %v = load i8, ptr addrspace(1) %elems.join, align 1
  ret i8 %v
}

; The array PHI keeps the array of the previous iteration while the address
; moves on to the reloaded one.
define i8 @stale_base_on_backedge(ptr %data, i32 %n) gc "cangjie" {
entry:
  %arr0 = load ptr addrspace(1), ptr %data, align 4
  %elems0 = getelementptr i8, ptr addrspace(1) %arr0, i32 16
  br label %header

header:
  %elems = phi ptr addrspace(1) [ %elems0, %entry ], [ %elems.join, %join ]
  %arr = phi ptr addrspace(1) [ %arr0, %entry ], [ %arr, %join ]
  %i = phi i32 [ 0, %entry ], [ %i.next, %join ]
  %c = load i8, ptr addrspace(1) %elems, align 1
  %again = icmp eq i8 %c, 61
  br i1 %again, label %reload, label %join

reload:
  %arr1 = load ptr addrspace(1), ptr %data, align 4
  %elems1 = getelementptr i8, ptr addrspace(1) %arr1, i32 16
  br label %join

join:
  %elems.join = phi ptr addrspace(1) [ %elems1, %reload ], [ %elems, %header ]
  %arr.join = phi ptr addrspace(1) [ %arr1, %reload ], [ %arr, %header ]
  call void @collect()
  call void @use(ptr addrspace(1) %arr.join)
  %i.next = add i32 %i, 1
  %more = icmp slt i32 %i.next, %n
  br i1 %more, label %header, label %exit

exit:
  %v = load i8, ptr addrspace(1) %elems.join, align 1
  ret i8 %v
}

; The integer does not come from any reference.
define i8 @unknown_inttoptr(i1 %c, i32 %raw, ptr addrspace(1) %obj) gc "cangjie" {
entry:
  br i1 %c, label %cast, label %join

cast:
  %q = inttoptr i32 %raw to ptr addrspace(1)
  br label %join

join:
  %p = phi ptr addrspace(1) [ %q, %cast ], [ %obj, %entry ]
  %base = phi ptr addrspace(1) [ %obj, %cast ], [ %obj, %entry ]
  call void @collect()
  %v = load i8, ptr addrspace(1) %p, align 1
  call void @use(ptr addrspace(1) %base)
  ret i8 %v
}
