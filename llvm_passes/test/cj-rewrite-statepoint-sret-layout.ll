; RUN: split-file %s %t
; RUN: opt -passes=cj-rewrite-statepoint,verify -S %t/match.ll 2>&1 | FileCheck %s --implicit-check-not=sret-arg-unregistered
; RUN: opt -cj-spp-reject-unregistered-sret-arg=true -passes=cj-rewrite-statepoint,verify -disable-output %t/match.ll 2>&1 | count 0
; RUN: opt -passes=cj-rewrite-statepoint,verify -disable-output %t/offset.ll 2>&1 | FileCheck %s --check-prefix=OFFSET
; RUN: opt -passes=cj-rewrite-statepoint,verify -disable-output %t/size.ll 2>&1 | FileCheck %s --check-prefix=SIZE
; RUN: not --crash opt -cj-spp-reject-unregistered-sret-arg=true -passes=cj-rewrite-statepoint \
; RUN:   -disable-output %t/offset.ll 2>&1 | FileCheck %s --check-prefixes=OFFSET,FATAL
; RUN: not --crash opt -cj-spp-reject-unregistered-sret-arg=true -passes=cj-rewrite-statepoint \
; RUN:   -disable-output %t/size.ll 2>&1 | FileCheck %s --check-prefixes=SIZE,FATAL
; RUN: opt -passes=cj-rewrite-statepoint,verify -disable-output %t/slots.ll 2>&1 | FileCheck %s --check-prefix=SLOTS

;--- match.ll
target triple = "x86_64-unknown-linux-gnu"
%A = type { i64, ptr addrspace(1), ptr addrspace(1) }
%B = type { i64, ptr addrspace(1), ptr addrspace(1) }
%nested = type { i32, i32, [2 x { ptr addrspace(1) }] }

declare void @produce(ptr noalias sret(%A)) gc "cangjie"
define private void @0(ptr noalias sret(%A) %out) gc "cangjie" {
  ret void
}

; MergeFunctions forwards the thunk's own slot with the callee's sret type.
; CHECK-LABEL: define void @thunk(
; CHECK: @llvm.cj.gc.statepoint{{.*}} @produce
define void @thunk(ptr noalias sret(%B) %out) gc "cangjie" {
  call void @produce(ptr sret(%A) %out)
  ret void
}

; CHECK-LABEL: define void @weak_thunk(
; CHECK: @llvm.cj.gc.statepoint{{.*}} @0
define void @weak_thunk(ptr noalias sret(%B) %out) gc "cangjie" {
  call void @0(ptr sret(%A) %out)
  ret void
}

; Only GC offsets matter. The extra non-GC field at byte 4 is harmless.
; CHECK-LABEL: define void @local(
; CHECK: @llvm.cj.gc.statepoint{{.*}} @produce{{.*}}"struct-live"(ptr %out)
define void @local() gc "cangjie" {
  %out = alloca %nested
  call void @produce(ptr sret(%A) %out)
  ret void
}

;--- offset.ll
target triple = "x86_64-unknown-linux-gnu"
%A = type { ptr addrspace(1), ptr addrspace(1), i64 }
%B = type { ptr addrspace(1), i64, ptr addrspace(1) }
define private void @0(ptr noalias sret(%A) %out) gc "cangjie" {
  ret void
}

; Same size and reference count, but the second reference moved.
; OFFSET: sret-arg-unregistered wrong_offset <unnamed>
define void @wrong_offset(ptr noalias sret(%B) %out) gc "cangjie" {
  call void @0(ptr sret(%A) %out)
  ret void
}

;--- size.ll
target triple = "x86_64-unknown-linux-gnu"
%A = type { ptr addrspace(1), i64 }
%B = type { ptr addrspace(1) }
declare void @produce(ptr noalias sret(%A)) gc "cangjie"

; Same reference offsets, but the slot is too small.
; SIZE: sret-arg-unregistered wrong_size produce
; FATAL: LLVM ERROR: Cangjie sret argument is not a registered root
define void @wrong_size(ptr noalias sret(%B) %out) gc "cangjie" {
  call void @produce(ptr sret(%A) %out)
  ret void
}

;--- slots.ll
target triple = "x86_64-unknown-linux-gnu"
%A = type { ptr addrspace(1) }
%B = type { ptr addrspace(1) }
declare void @produce(ptr noalias sret(%A)) gc "cangjie"

; Matching offsets cannot turn arrays, subobjects or scalar slots into
; registered whole structs.
; SLOTS: sret-arg-unregistered counted produce
; SLOTS-NEXT: sret-arg-unregistered array produce
; SLOTS-NEXT: sret-arg-unregistered subobject produce
; SLOTS-NEXT: sret-arg-unregistered scalar produce
; SLOTS-NEXT: sret-arg-unregistered missing_ref <indirect>
define void @counted() gc "cangjie" {
  %out = alloca %B, i32 2
  call void @produce(ptr sret(%A) %out)
  ret void
}

define void @array() gc "cangjie" {
  %out = alloca [1 x %B]
  call void @produce(ptr sret(%A) %out)
  ret void
}

define void @subobject() gc "cangjie" {
  %outer = alloca { %B }
  %out = getelementptr { %B }, ptr %outer, i32 0, i32 0
  call void @produce(ptr sret(%A) %out)
  ret void
}

define void @scalar() gc "cangjie" {
  %out = alloca ptr addrspace(1)
  call void @produce(ptr sret(%A) %out)
  ret void
}

; The local slot tracks only the first of the two references.
define void @missing_ref(ptr %produce) gc "cangjie" {
  %out = alloca { ptr addrspace(1), i64 }
  call void %produce(ptr noalias sret({ ptr addrspace(1), ptr addrspace(1) }) %out)
  ret void
}
