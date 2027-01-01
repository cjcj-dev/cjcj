; RUN: opt -passes=cj-wasm-roots,verify -S %s -o - | FileCheck %s

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

declare void @collect()
declare void @use_ref(ptr addrspace(1))
declare ptr addrspace(1) @alloc_obj()

; The object start must be published however long the address chain is. The
; walk used to stop after 64 links and take the link it reached for the object:
; here an address 800 bytes before it, which the collector cannot resolve.

; CHECK-LABEL: define void @deep_chain(
; CHECK: %obj = call ptr addrspace(1) @alloc_obj()
; CHECK: store ptr addrspace(1) %obj, ptr
; CHECK: call void @collect()
define void @deep_chain() gc "cangjie" {
entry:
  %obj = call ptr addrspace(1) @alloc_obj()
  %obj0 = getelementptr i8, ptr addrspace(1) %obj, i32 -800
  %obj1 = getelementptr inbounds i8, ptr addrspace(1) %obj0, i32 1
  %obj2 = getelementptr inbounds i8, ptr addrspace(1) %obj1, i32 1
  %obj3 = getelementptr inbounds i8, ptr addrspace(1) %obj2, i32 1
  %obj4 = getelementptr inbounds i8, ptr addrspace(1) %obj3, i32 1
  %obj5 = getelementptr inbounds i8, ptr addrspace(1) %obj4, i32 1
  %obj6 = getelementptr inbounds i8, ptr addrspace(1) %obj5, i32 1
  %obj7 = getelementptr inbounds i8, ptr addrspace(1) %obj6, i32 1
  %obj8 = getelementptr inbounds i8, ptr addrspace(1) %obj7, i32 1
  %obj9 = getelementptr inbounds i8, ptr addrspace(1) %obj8, i32 1
  %obj10 = getelementptr inbounds i8, ptr addrspace(1) %obj9, i32 1
  %obj11 = getelementptr inbounds i8, ptr addrspace(1) %obj10, i32 1
  %obj12 = getelementptr inbounds i8, ptr addrspace(1) %obj11, i32 1
  %obj13 = getelementptr inbounds i8, ptr addrspace(1) %obj12, i32 1
  %obj14 = getelementptr inbounds i8, ptr addrspace(1) %obj13, i32 1
  %obj15 = getelementptr inbounds i8, ptr addrspace(1) %obj14, i32 1
  %obj16 = getelementptr inbounds i8, ptr addrspace(1) %obj15, i32 1
  %obj17 = getelementptr inbounds i8, ptr addrspace(1) %obj16, i32 1
  %obj18 = getelementptr inbounds i8, ptr addrspace(1) %obj17, i32 1
  %obj19 = getelementptr inbounds i8, ptr addrspace(1) %obj18, i32 1
  %obj20 = getelementptr inbounds i8, ptr addrspace(1) %obj19, i32 1
  %obj21 = getelementptr inbounds i8, ptr addrspace(1) %obj20, i32 1
  %obj22 = getelementptr inbounds i8, ptr addrspace(1) %obj21, i32 1
  %obj23 = getelementptr inbounds i8, ptr addrspace(1) %obj22, i32 1
  %obj24 = getelementptr inbounds i8, ptr addrspace(1) %obj23, i32 1
  %obj25 = getelementptr inbounds i8, ptr addrspace(1) %obj24, i32 1
  %obj26 = getelementptr inbounds i8, ptr addrspace(1) %obj25, i32 1
  %obj27 = getelementptr inbounds i8, ptr addrspace(1) %obj26, i32 1
  %obj28 = getelementptr inbounds i8, ptr addrspace(1) %obj27, i32 1
  %obj29 = getelementptr inbounds i8, ptr addrspace(1) %obj28, i32 1
  %obj30 = getelementptr inbounds i8, ptr addrspace(1) %obj29, i32 1
  %obj31 = getelementptr inbounds i8, ptr addrspace(1) %obj30, i32 1
  %obj32 = getelementptr inbounds i8, ptr addrspace(1) %obj31, i32 1
  %obj33 = getelementptr inbounds i8, ptr addrspace(1) %obj32, i32 1
  %obj34 = getelementptr inbounds i8, ptr addrspace(1) %obj33, i32 1
  %obj35 = getelementptr inbounds i8, ptr addrspace(1) %obj34, i32 1
  %obj36 = getelementptr inbounds i8, ptr addrspace(1) %obj35, i32 1
  %obj37 = getelementptr inbounds i8, ptr addrspace(1) %obj36, i32 1
  %obj38 = getelementptr inbounds i8, ptr addrspace(1) %obj37, i32 1
  %obj39 = getelementptr inbounds i8, ptr addrspace(1) %obj38, i32 1
  %obj40 = getelementptr inbounds i8, ptr addrspace(1) %obj39, i32 1
  %obj41 = getelementptr inbounds i8, ptr addrspace(1) %obj40, i32 1
  %obj42 = getelementptr inbounds i8, ptr addrspace(1) %obj41, i32 1
  %obj43 = getelementptr inbounds i8, ptr addrspace(1) %obj42, i32 1
  %obj44 = getelementptr inbounds i8, ptr addrspace(1) %obj43, i32 1
  %obj45 = getelementptr inbounds i8, ptr addrspace(1) %obj44, i32 1
  %obj46 = getelementptr inbounds i8, ptr addrspace(1) %obj45, i32 1
  %obj47 = getelementptr inbounds i8, ptr addrspace(1) %obj46, i32 1
  %obj48 = getelementptr inbounds i8, ptr addrspace(1) %obj47, i32 1
  %obj49 = getelementptr inbounds i8, ptr addrspace(1) %obj48, i32 1
  %obj50 = getelementptr inbounds i8, ptr addrspace(1) %obj49, i32 1
  %obj51 = getelementptr inbounds i8, ptr addrspace(1) %obj50, i32 1
  %obj52 = getelementptr inbounds i8, ptr addrspace(1) %obj51, i32 1
  %obj53 = getelementptr inbounds i8, ptr addrspace(1) %obj52, i32 1
  %obj54 = getelementptr inbounds i8, ptr addrspace(1) %obj53, i32 1
  %obj55 = getelementptr inbounds i8, ptr addrspace(1) %obj54, i32 1
  %obj56 = getelementptr inbounds i8, ptr addrspace(1) %obj55, i32 1
  %obj57 = getelementptr inbounds i8, ptr addrspace(1) %obj56, i32 1
  %obj58 = getelementptr inbounds i8, ptr addrspace(1) %obj57, i32 1
  %obj59 = getelementptr inbounds i8, ptr addrspace(1) %obj58, i32 1
  %obj60 = getelementptr inbounds i8, ptr addrspace(1) %obj59, i32 1
  %obj61 = getelementptr inbounds i8, ptr addrspace(1) %obj60, i32 1
  %obj62 = getelementptr inbounds i8, ptr addrspace(1) %obj61, i32 1
  %obj63 = getelementptr inbounds i8, ptr addrspace(1) %obj62, i32 1
  %obj64 = getelementptr inbounds i8, ptr addrspace(1) %obj63, i32 1
  %obj65 = getelementptr inbounds i8, ptr addrspace(1) %obj64, i32 1
  %obj66 = getelementptr inbounds i8, ptr addrspace(1) %obj65, i32 1
  %obj67 = getelementptr inbounds i8, ptr addrspace(1) %obj66, i32 1
  %obj68 = getelementptr inbounds i8, ptr addrspace(1) %obj67, i32 1
  %obj69 = getelementptr inbounds i8, ptr addrspace(1) %obj68, i32 1
  call void @collect()
  call void @use_ref(ptr addrspace(1) %obj69)
  ret void
}

; A merge of such addresses needs the object next to the merged address.
; CHECK-LABEL: define void @deep_merge(
; CHECK: join:
; CHECK: [[BASE:%.*]] = phi ptr addrspace(1) [ %a, %left ], [ %b, %right ]
; CHECK: store ptr addrspace(1) [[BASE]], ptr
; CHECK: call void @collect()
define void @deep_merge(i1 %cond) gc "cangjie" {
entry:
  br i1 %cond, label %left, label %right

left:
  %a = call ptr addrspace(1) @alloc_obj()
  %a0 = getelementptr i8, ptr addrspace(1) %a, i32 -800
  %a1 = getelementptr inbounds i8, ptr addrspace(1) %a0, i32 1
  %a2 = getelementptr inbounds i8, ptr addrspace(1) %a1, i32 1
  %a3 = getelementptr inbounds i8, ptr addrspace(1) %a2, i32 1
  %a4 = getelementptr inbounds i8, ptr addrspace(1) %a3, i32 1
  %a5 = getelementptr inbounds i8, ptr addrspace(1) %a4, i32 1
  %a6 = getelementptr inbounds i8, ptr addrspace(1) %a5, i32 1
  %a7 = getelementptr inbounds i8, ptr addrspace(1) %a6, i32 1
  %a8 = getelementptr inbounds i8, ptr addrspace(1) %a7, i32 1
  %a9 = getelementptr inbounds i8, ptr addrspace(1) %a8, i32 1
  %a10 = getelementptr inbounds i8, ptr addrspace(1) %a9, i32 1
  %a11 = getelementptr inbounds i8, ptr addrspace(1) %a10, i32 1
  %a12 = getelementptr inbounds i8, ptr addrspace(1) %a11, i32 1
  %a13 = getelementptr inbounds i8, ptr addrspace(1) %a12, i32 1
  %a14 = getelementptr inbounds i8, ptr addrspace(1) %a13, i32 1
  %a15 = getelementptr inbounds i8, ptr addrspace(1) %a14, i32 1
  %a16 = getelementptr inbounds i8, ptr addrspace(1) %a15, i32 1
  %a17 = getelementptr inbounds i8, ptr addrspace(1) %a16, i32 1
  %a18 = getelementptr inbounds i8, ptr addrspace(1) %a17, i32 1
  %a19 = getelementptr inbounds i8, ptr addrspace(1) %a18, i32 1
  %a20 = getelementptr inbounds i8, ptr addrspace(1) %a19, i32 1
  %a21 = getelementptr inbounds i8, ptr addrspace(1) %a20, i32 1
  %a22 = getelementptr inbounds i8, ptr addrspace(1) %a21, i32 1
  %a23 = getelementptr inbounds i8, ptr addrspace(1) %a22, i32 1
  %a24 = getelementptr inbounds i8, ptr addrspace(1) %a23, i32 1
  %a25 = getelementptr inbounds i8, ptr addrspace(1) %a24, i32 1
  %a26 = getelementptr inbounds i8, ptr addrspace(1) %a25, i32 1
  %a27 = getelementptr inbounds i8, ptr addrspace(1) %a26, i32 1
  %a28 = getelementptr inbounds i8, ptr addrspace(1) %a27, i32 1
  %a29 = getelementptr inbounds i8, ptr addrspace(1) %a28, i32 1
  %a30 = getelementptr inbounds i8, ptr addrspace(1) %a29, i32 1
  %a31 = getelementptr inbounds i8, ptr addrspace(1) %a30, i32 1
  %a32 = getelementptr inbounds i8, ptr addrspace(1) %a31, i32 1
  %a33 = getelementptr inbounds i8, ptr addrspace(1) %a32, i32 1
  %a34 = getelementptr inbounds i8, ptr addrspace(1) %a33, i32 1
  %a35 = getelementptr inbounds i8, ptr addrspace(1) %a34, i32 1
  %a36 = getelementptr inbounds i8, ptr addrspace(1) %a35, i32 1
  %a37 = getelementptr inbounds i8, ptr addrspace(1) %a36, i32 1
  %a38 = getelementptr inbounds i8, ptr addrspace(1) %a37, i32 1
  %a39 = getelementptr inbounds i8, ptr addrspace(1) %a38, i32 1
  %a40 = getelementptr inbounds i8, ptr addrspace(1) %a39, i32 1
  %a41 = getelementptr inbounds i8, ptr addrspace(1) %a40, i32 1
  %a42 = getelementptr inbounds i8, ptr addrspace(1) %a41, i32 1
  %a43 = getelementptr inbounds i8, ptr addrspace(1) %a42, i32 1
  %a44 = getelementptr inbounds i8, ptr addrspace(1) %a43, i32 1
  %a45 = getelementptr inbounds i8, ptr addrspace(1) %a44, i32 1
  %a46 = getelementptr inbounds i8, ptr addrspace(1) %a45, i32 1
  %a47 = getelementptr inbounds i8, ptr addrspace(1) %a46, i32 1
  %a48 = getelementptr inbounds i8, ptr addrspace(1) %a47, i32 1
  %a49 = getelementptr inbounds i8, ptr addrspace(1) %a48, i32 1
  %a50 = getelementptr inbounds i8, ptr addrspace(1) %a49, i32 1
  %a51 = getelementptr inbounds i8, ptr addrspace(1) %a50, i32 1
  %a52 = getelementptr inbounds i8, ptr addrspace(1) %a51, i32 1
  %a53 = getelementptr inbounds i8, ptr addrspace(1) %a52, i32 1
  %a54 = getelementptr inbounds i8, ptr addrspace(1) %a53, i32 1
  %a55 = getelementptr inbounds i8, ptr addrspace(1) %a54, i32 1
  %a56 = getelementptr inbounds i8, ptr addrspace(1) %a55, i32 1
  %a57 = getelementptr inbounds i8, ptr addrspace(1) %a56, i32 1
  %a58 = getelementptr inbounds i8, ptr addrspace(1) %a57, i32 1
  %a59 = getelementptr inbounds i8, ptr addrspace(1) %a58, i32 1
  %a60 = getelementptr inbounds i8, ptr addrspace(1) %a59, i32 1
  %a61 = getelementptr inbounds i8, ptr addrspace(1) %a60, i32 1
  %a62 = getelementptr inbounds i8, ptr addrspace(1) %a61, i32 1
  %a63 = getelementptr inbounds i8, ptr addrspace(1) %a62, i32 1
  %a64 = getelementptr inbounds i8, ptr addrspace(1) %a63, i32 1
  %a65 = getelementptr inbounds i8, ptr addrspace(1) %a64, i32 1
  %a66 = getelementptr inbounds i8, ptr addrspace(1) %a65, i32 1
  %a67 = getelementptr inbounds i8, ptr addrspace(1) %a66, i32 1
  %a68 = getelementptr inbounds i8, ptr addrspace(1) %a67, i32 1
  %a69 = getelementptr inbounds i8, ptr addrspace(1) %a68, i32 1
  br label %join

right:
  %b = call ptr addrspace(1) @alloc_obj()
  %b0 = getelementptr i8, ptr addrspace(1) %b, i32 8
  br label %join

join:
  %derived = phi ptr addrspace(1) [ %a69, %left ], [ %b0, %right ]
  call void @collect()
  call void @use_ref(ptr addrspace(1) %derived)
  ret void
}

; An unreachable block may hold a cyclic chain: the walk has to end.
; CHECK-LABEL: define void @cyclic_chain(
define void @cyclic_chain(ptr addrspace(1) %obj) gc "cangjie" {
entry:
  call void @collect()
  call void @use_ref(ptr addrspace(1) %obj)
  ret void

dead:
  %p = getelementptr i8, ptr addrspace(1) %q, i32 1
  %q = getelementptr i8, ptr addrspace(1) %p, i32 1
  call void @collect()
  call void @use_ref(ptr addrspace(1) %q)
  br label %dead
}
