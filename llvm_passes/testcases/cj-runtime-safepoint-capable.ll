; RUN: split-file %s %t
; RUN: opt -passes='cj-runtime-lowering,verify' -S < %t/lower.ll | FileCheck %s --check-prefix=LOWER
; RUN: opt -passes='cj-runtime-lowering,function(early-cse<memssa>),cgscc(function-attrs),verify' -S < %t/lower.ll | FileCheck %s --check-prefix=CSE
; RUN: opt -passes='cj-runtime-lowering,cj-rewrite-statepoint,verify' -S < %t/lower.ll | FileCheck %s --check-prefix=RSP
; RUN: opt -passes='cj-runtime-lowering,cj-rewrite-statepoint,cj-ir-verify<post-statepoint>,verify' -disable-output < %t/lower.ll
; RUN: opt -passes=cj-ir-verifier -cj-ir-verifier-mode=report -disable-output %t/verifier.ll 2>&1 | FileCheck %s --check-prefix=VERIFIER --implicit-check-not=leaf_array_gc_count

; These runtime entry points can enter a saferegion or throw a managed
; exception, so they must:
;  1. Lower without "gc-leaf-function" and without narrow memory(...) effects
;     (and without nounwind for CJ_MRT_PreInitializePackage);
;  2. Prevent early-cse from folding weakref loads across stop.cpu.profiling
;     and prevent function-attrs from inferring nounwind on pre_init's caller;
;  3. Rewrite into gc.statepoint calls with live GC pointers relocated;
;  4. Report SafepointCapable=true in RuntimeMap for pre-lowering verification.

;--- lower.ll
declare void @llvm.cj.pre.initialize.package(ptr)
declare i1 @llvm.cj.dump.heap.data(i32)
declare i1 @llvm.cj.stop.cpu.profiling(i32)
declare ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1), ptr addrspace(1))

; LOWER-LABEL: define ptr addrspace(1) @pre_init(
; LOWER: call void @CJ_MRT_PreInitializePackage(ptr %pkg){{$}}
; LOWER: ret ptr addrspace(1) %obj
;
; CSE: define ptr addrspace(1) @pre_init({{.*}}) gc "cangjie" {
; CSE: call void @CJ_MRT_PreInitializePackage(ptr %pkg){{$}}
;
; RSP-LABEL: define ptr addrspace(1) @pre_init(
; RSP: [[TOK:%.*]] = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(void (ptr)) @CJ_MRT_PreInitializePackage, i32 1, i32 0, ptr %pkg) [ "gc-live"(ptr addrspace(1) %obj) ]
; RSP: [[RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOK]], i32 0, i32 0)
; RSP: ret ptr addrspace(1) [[RELOC]]
define ptr addrspace(1) @pre_init(ptr %pkg, ptr addrspace(1) %obj) gc "cangjie" {
  call void @llvm.cj.pre.initialize.package(ptr %pkg) nounwind memory(inaccessiblemem: readwrite)
  ret ptr addrspace(1) %obj
}

; LOWER-LABEL: define ptr addrspace(1) @dump_heap(
; LOWER: [[RES:%.*]] = call i1 @CJ_MCC_DumpCJHeapData(i32 %fd){{$}}
; LOWER: store i1 [[RES]], ptr %out
; LOWER: ret ptr addrspace(1) %obj
;
; RSP-LABEL: define ptr addrspace(1) @dump_heap(
; RSP: [[TOK:%.*]] = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(i1 (i32)) @CJ_MCC_DumpCJHeapData, i32 1, i32 0, i32 %fd) [ "gc-live"(ptr addrspace(1) %obj) ]
; RSP-DAG: [[RES:%.*]] = call i1 @llvm.cj.gc.result.i1(token [[TOK]])
; RSP-DAG: [[RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOK]], i32 0, i32 0)
; RSP: store i1 [[RES]], ptr %out
; RSP: ret ptr addrspace(1) [[RELOC]]
define ptr addrspace(1) @dump_heap(i32 %fd, ptr %out, ptr addrspace(1) %obj) gc "cangjie" {
  %ok = call i1 @llvm.cj.dump.heap.data(i32 %fd) memory(inaccessiblemem: readwrite)
  store i1 %ok, ptr %out
  ret ptr addrspace(1) %obj
}

; LOWER-LABEL: define ptr addrspace(1) @stop_prof(
; LOWER: [[RES:%.*]] = call i1 @CJ_MCC_StopCpuProfiling(i32 %fd){{$}}
; LOWER: store i1 [[RES]], ptr %out
; LOWER: ret ptr addrspace(1) %obj
;
; RSP-LABEL: define ptr addrspace(1) @stop_prof(
; RSP: [[TOK:%.*]] = call token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint(i64 0, i32 0, ptr elementtype(i1 (i32)) @CJ_MCC_StopCpuProfiling, i32 1, i32 0, i32 %fd) [ "gc-live"(ptr addrspace(1) %obj) ]
; RSP-DAG: [[RES:%.*]] = call i1 @llvm.cj.gc.result.i1(token [[TOK]])
; RSP-DAG: [[RELOC:%.*]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token [[TOK]], i32 0, i32 0)
; RSP: store i1 [[RES]], ptr %out
; RSP: ret ptr addrspace(1) [[RELOC]]
define ptr addrspace(1) @stop_prof(i32 %fd, ptr %out, ptr addrspace(1) %obj) gc "cangjie" {
  %ok = call i1 @llvm.cj.stop.cpu.profiling(i32 %fd) memory(inaccessiblemem: readwrite)
  store i1 %ok, ptr %out
  ret ptr addrspace(1) %obj
}

; StopCpuProfiling enters a saferegion where GC can clear weak references, so
; early-cse<memssa> must not fold the second gcread.weakref into the first.
; CSE-LABEL: define i1 @weakref_across_stop_prof(
; CSE: [[A:%.*]] = call ptr addrspace(1) @llvm.cj.gcread.weakref(
; CSE: call i1 @CJ_MCC_StopCpuProfiling(i32 %fd){{$}}
; CSE: [[B:%.*]] = call ptr addrspace(1) @llvm.cj.gcread.weakref(
; CSE: [[EQ:%.*]] = icmp eq ptr addrspace(1) [[A]], [[B]]
; CSE: ret i1 [[EQ]]
define i1 @weakref_across_stop_prof(i32 %fd, ptr addrspace(1) %obj, ptr addrspace(1) %slot) gc "cangjie" {
  %a = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %ok = call i1 @llvm.cj.stop.cpu.profiling(i32 %fd) memory(inaccessiblemem: readwrite)
  %b = call ptr addrspace(1) @llvm.cj.gcread.weakref(ptr addrspace(1) %obj, ptr addrspace(1) %slot)
  %eq = icmp eq ptr addrspace(1) %a, %b
  ret i1 %eq
}

; LOWER-DAG: declare void @CJ_MRT_PreInitializePackage(ptr) #[[PREINIT:[0-9]+]]
; LOWER-DAG: declare i1 @CJ_MCC_DumpCJHeapData(i32) #[[SAFEPOINT:[0-9]+]]
; LOWER-DAG: declare i1 @CJ_MCC_StopCpuProfiling(i32) #[[SAFEPOINT]]
; LOWER-DAG: attributes #[[PREINIT]] = { "cj-runtime" }
; LOWER-DAG: attributes #[[SAFEPOINT]] = { nounwind "cj-runtime" }

;--- verifier.ll
%ArrayBase = type { i64, i64 }
%Pair = type { i64, i64 }
%ArrayLayout.Pair = type { %ArrayBase, [0 x %Pair] }
%Array = type { ptr addrspace(1), i64, i64 }

declare void @llvm.cj.gcread.struct.i64(ptr, ptr addrspace(1), ptr addrspace(1), i64)
declare void @llvm.cj.pre.initialize.package(ptr)
declare i1 @llvm.cj.dump.heap.data(i32)
declare i1 @llvm.cj.stop.cpu.profiling(i32)
declare i64 @llvm.cj.get.gc.count.i64()
declare void @llvm.cj.memset.p0(ptr, i8, i64, i1)
declare void @llvm.memcpy.p1.p0.i64(ptr addrspace(1), ptr, i64, i1)

; Pre-lowering CJIRVerifier queries RuntimeMap[id].SafepointCapable to reject
; a gcread.struct Array<T>.data snapshot used across a safepoint-capable
; intrinsic while still accepting a true GC-leaf intrinsic.
; VERIFIER: module function rule
; VERIFIER-NEXT: stale_array_pre_init Bare memcpy/memmove payload provenance is unknown
; VERIFIER-NEXT: stale_array_dump_heap Bare memcpy/memmove payload provenance is unknown
; VERIFIER-NEXT: stale_array_stop_prof Bare memcpy/memmove payload provenance is unknown

define void @stale_array_pre_init(ptr addrspace(1) %holder, ptr addrspace(1) %field, ptr %pkg, i64 %idx) gc "cangjie" {
  %arr = alloca %Array
  %src = alloca %Pair
  call void @llvm.cj.memset.p0(ptr %arr, i8 0, i64 24, i1 false)
  call void @llvm.cj.gcread.struct.i64(ptr %arr, ptr addrspace(1) %holder, ptr addrspace(1) %field, i64 24), !AggType !0
  call void @llvm.cj.pre.initialize.package(ptr %pkg)
  %data.slot = getelementptr %Array, ptr %arr, i64 0, i32 0
  %data = load ptr addrspace(1), ptr %data.slot
  %hdr = getelementptr ptr, ptr addrspace(1) %data, i64 1
  %dst = getelementptr %ArrayLayout.Pair, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %idx
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %dst, ptr %src, i64 16, i1 false)
  ret void
}

define void @stale_array_dump_heap(ptr addrspace(1) %holder, ptr addrspace(1) %field, i32 %fd, i64 %idx) gc "cangjie" {
  %arr = alloca %Array
  %src = alloca %Pair
  call void @llvm.cj.memset.p0(ptr %arr, i8 0, i64 24, i1 false)
  call void @llvm.cj.gcread.struct.i64(ptr %arr, ptr addrspace(1) %holder, ptr addrspace(1) %field, i64 24), !AggType !0
  %ok = call i1 @llvm.cj.dump.heap.data(i32 %fd)
  %data.slot = getelementptr %Array, ptr %arr, i64 0, i32 0
  %data = load ptr addrspace(1), ptr %data.slot
  %hdr = getelementptr ptr, ptr addrspace(1) %data, i64 1
  %dst = getelementptr %ArrayLayout.Pair, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %idx
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %dst, ptr %src, i64 16, i1 false)
  ret void
}

define void @stale_array_stop_prof(ptr addrspace(1) %holder, ptr addrspace(1) %field, i32 %fd, i64 %idx) gc "cangjie" {
  %arr = alloca %Array
  %src = alloca %Pair
  call void @llvm.cj.memset.p0(ptr %arr, i8 0, i64 24, i1 false)
  call void @llvm.cj.gcread.struct.i64(ptr %arr, ptr addrspace(1) %holder, ptr addrspace(1) %field, i64 24), !AggType !0
  %ok = call i1 @llvm.cj.stop.cpu.profiling(i32 %fd)
  %data.slot = getelementptr %Array, ptr %arr, i64 0, i32 0
  %data = load ptr addrspace(1), ptr %data.slot
  %hdr = getelementptr ptr, ptr addrspace(1) %data, i64 1
  %dst = getelementptr %ArrayLayout.Pair, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %idx
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %dst, ptr %src, i64 16, i1 false)
  ret void
}

define void @leaf_array_gc_count(ptr addrspace(1) %holder, ptr addrspace(1) %field, i64 %idx) gc "cangjie" {
  %arr = alloca %Array
  %src = alloca %Pair
  call void @llvm.cj.memset.p0(ptr %arr, i8 0, i64 24, i1 false)
  call void @llvm.cj.gcread.struct.i64(ptr %arr, ptr addrspace(1) %holder, ptr addrspace(1) %field, i64 24), !AggType !0
  %n = call i64 @llvm.cj.get.gc.count.i64()
  %data.slot = getelementptr %Array, ptr %arr, i64 0, i32 0
  %data = load ptr addrspace(1), ptr %data.slot
  %hdr = getelementptr ptr, ptr addrspace(1) %data, i64 1
  %dst = getelementptr %ArrayLayout.Pair, ptr addrspace(1) %hdr, i64 0, i32 1, i64 %idx
  call void @llvm.memcpy.p1.p0.i64(ptr addrspace(1) %dst, ptr %src, i64 16, i1 false)
  ret void
}

!0 = !{%Array undef}
