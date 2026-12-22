; RUN: opt %s -aa-pipeline=cj-alias-analysis -passes=aa-eval -print-all-alias-modref-info -disable-output 2>&1 | FileCheck %s
; RUN: opt %s -aa-pipeline=basic-aa,cj-alias-analysis -passes=gvn -S | FileCheck %s --check-prefix=GVN

; A pointer from the caller may point to a global, whatever its address space.
; Codegen passes a global receiver as addrspacecast (ptr @g to ptr addrspace(1)).

@g = internal global i64 0

declare noalias ptr addrspace(1) @new() "cj-heapmalloc"

; CHECK-LABEL: Function: receiver:
; CHECK: MayAlias: i64 addrspace(1)* %this, i64* @g
; GVN-LABEL: @receiver(
; GVN: %v = load i64, ptr @g
; GVN-NEXT: ret i64 %v
define i64 @receiver(ptr addrspace(1) %this) gc "cangjie" {
  store i64 1, ptr @g
  store i64 7, ptr addrspace(1) %this
  %v = load i64, ptr @g
  ret i64 %v
}

; CHECK-LABEL: Function: plain_arg:
; CHECK: MayAlias: i64* %p, i64* @g
; GVN-LABEL: @plain_arg(
; GVN: %v = load i64, ptr @g
; GVN-NEXT: ret i64 %v
define i64 @plain_arg(ptr %p) gc "cangjie" {
  store i64 1, ptr @g
  store i64 7, ptr %p
  %v = load i64, ptr @g
  ret i64 %v
}

; CHECK-LABEL: Function: selected:
; CHECK: MayAlias: i64 addrspace(1)* %s, i64* @g
define i64 @selected(i1 %c, ptr addrspace(1) %a, ptr addrspace(1) %b) gc "cangjie" {
  %s = select i1 %c, ptr addrspace(1) %a, ptr addrspace(1) %b
  store i64 1, ptr @g
  store i64 7, ptr addrspace(1) %s
  %v = load i64, ptr @g
  ret i64 %v
}

; Objects allocated in the function still differ from globals and plain arguments.
; CHECK-LABEL: Function: local_objects:
; CHECK-DAG: NoAlias: i64* %a, i64* @g
; CHECK-DAG: NoAlias: i64 addrspace(1)* %o, i64* @g
; CHECK-DAG: NoAlias: i64 addrspace(1)* %o, i64* %p
define void @local_objects(ptr %p) gc "cangjie" {
  %a = alloca i64
  %o = call ptr addrspace(1) @new()
  store i64 1, ptr %a
  store i64 2, ptr addrspace(1) %o
  store i64 3, ptr @g
  store i64 4, ptr %p
  ret void
}
