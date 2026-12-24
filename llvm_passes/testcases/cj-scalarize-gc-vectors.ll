; RUN: opt -passes=cj-scalarize-gc-vectors,verify -S %s | FileCheck %s
; RUN: opt -passes=cj-scalarize-gc-vectors,cj-rewrite-statepoint,verify -S %s | FileCheck %s --check-prefix=GC
; RUN: opt -mtriple=wasm32-unknown-wasi -passes=cj-scalarize-gc-vectors,cj-wasm-roots,verify -S %s | FileCheck %s --check-prefix=WASM
; RUN: opt -passes=cangjie-o2,verify -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=ORDER
; RUN: not --crash opt -passes=cj-rewrite-statepoint -disable-output %s 2>&1 | FileCheck %s --check-prefix=GUARD
;
; ORDER: Running pass: SLPVectorizerPass on pair
; ORDER: Running pass: CJScalarizeGCPtrVectors
; ORDER: Running pass: CJBarrierOpt
; ORDER: Running pass: CJRewriteStatepoint
; ORDER-NOT: VectorizerPass
; ORDER: Running pass: CJWasmRootsPass
; ORDER-NOT: VectorizerPass
; GUARD: GC pointer vector live across safepoint in pair. Run cj-scalarize-gc-vectors

target triple = "x86_64-unknown-linux-gnu"
declare void @collect() gc "cangjie"

; SLP packed two adjacent fields into one SSA value before the call.
; CHECK-LABEL: define void @pair(
; CHECK: load ptr addrspace(1), ptr %src, align 16, !dbg ![[LOC:[0-9]+]]
; CHECK: load ptr addrspace(1), ptr %{{.*}}, align 8, !dbg ![[LOC]]
; CHECK: store ptr addrspace(1) %{{.*}}, ptr %dst, align 16, !dbg ![[LOC]]
; CHECK: store ptr addrspace(1) %{{.*}}, ptr %{{.*}}, align 8, !dbg ![[LOC]]
; GC-LABEL: define void @pair(
; GC: %[[A:[^ ]+]] = load ptr addrspace(1), ptr %src, align 16
; GC: %[[SRC:[^ ]+]] = getelementptr i8, ptr %src, i64 8
; GC: %[[B:[^ ]+]] = load ptr addrspace(1), ptr %[[SRC]], align 8
; GC: %[[T:[^ ]+]] = call token {{.*}}@llvm.cj.gc.statepoint
; GC-SAME: "gc-live"(ptr addrspace(1) %[[B]], ptr addrspace(1) %[[A]])
; GC-DAG: %[[RB:[^ ]+]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token %[[T]], i32 0, i32 0)
; GC-DAG: %[[RA:[^ ]+]] = call coldcc ptr addrspace(1) @llvm.cj.gc.relocate.p1(token %[[T]], i32 1, i32 1)
; GC: store ptr addrspace(1) %[[RA]], ptr %dst, align 16
; GC: %[[DST:[^ ]+]] = getelementptr i8, ptr %dst, i64 8
; GC: store ptr addrspace(1) %[[RB]], ptr %[[DST]], align 8
; WASM-LABEL: define void @pair(
; WASM: %wasm.root.frame = alloca { ptr, ptr, i32, [2 x ptr addrspace(1)] }
; WASM: %[[A:[^ ]+]] = load ptr addrspace(1), ptr %src, align 16
; WASM: %[[SRC:[^ ]+]] = getelementptr i8, ptr %src, i32 4
; WASM: %[[B:[^ ]+]] = load ptr addrspace(1), ptr %[[SRC]], align 4
; WASM-DAG: store ptr addrspace(1) %[[A]],
; WASM-DAG: store ptr addrspace(1) %[[B]],
; WASM: store i32 2,
; WASM-NEXT: call void @collect()
; WASM: getelementptr i8, ptr %dst, i32 4
define void @pair(ptr %src, ptr %dst) gc "cangjie" !dbg !11 {
  %v = load <2 x ptr addrspace(1)>, ptr %src, align 16, !dbg !12
  call void @collect(), !dbg !12
  store <2 x ptr addrspace(1)> %v, ptr %dst, align 16, !dbg !12
  ret void
}

; The new PHIs must precede the join's leading debug record (RemoveDIs).
; CHECK-LABEL: define ptr addrspace(1) @loop(
; CHECK: header:
; CHECK-NEXT: %[[X:[^ ]+]] = phi ptr addrspace(1) [ null, %entry ], [ %[[NEXT0:[^ ]+]], %header ]
; CHECK-NEXT: %[[Y:[^ ]+]] = phi ptr addrspace(1) [ null, %entry ], [ %[[NEXT1:[^ ]+]], %header ]
; CHECK-NEXT: #dbg_value(i64 %idx,
; CHECK-NEXT: %[[FIRST:[^ ]+]] = select i1 %c, ptr addrspace(1) %[[Y]], ptr addrspace(1) %p
; CHECK-NEXT: %[[SECOND:[^ ]+]] = select i1 %c, ptr addrspace(1) %[[X]], ptr addrspace(1) %q
; CHECK: %[[NEXT0]] = getelementptr inbounds i8, ptr addrspace(1) %[[FIRST]], i64 8
; CHECK: %[[NEXT1]] = getelementptr inbounds i8, ptr addrspace(1) %[[SECOND]], i64 16
; CHECK-COUNT-2: icmp eq ptr addrspace(1)
; CHECK-COUNT-2: insertelement <2 x i1>
; CHECK: icmp eq i64 %idx, 0
; CHECK: select i1 %{{.*}}, ptr addrspace(1) %[[NEXT0]], ptr addrspace(1) poison
; CHECK: icmp eq i64 %idx, 1
; CHECK: %[[OUT:[^ ]+]] = select i1 %{{.*}}, ptr addrspace(1) %[[NEXT1]],
; CHECK: ret ptr addrspace(1) %[[OUT]]
define ptr addrspace(1) @loop(ptr addrspace(1) %p, ptr addrspace(1) %q, i64 %idx, i1 %c) gc "cangjie" !dbg !4 {
entry:
  %a = insertelement <2 x ptr addrspace(1)> poison, ptr addrspace(1) %p, i32 0
  %b = insertelement <2 x ptr addrspace(1)> %a, ptr addrspace(1) %q, i32 1
  br label %header
header:
  %v = phi <2 x ptr addrspace(1)> [ zeroinitializer, %entry ], [ %next, %header ]
    #dbg_value(i64 %idx, !5, !DIExpression(), !6)
  %rev = shufflevector <2 x ptr addrspace(1)> %v, <2 x ptr addrspace(1)> %v, <2 x i32> <i32 1, i32 2>
  %chosen = select i1 %c, <2 x ptr addrspace(1)> %rev, <2 x ptr addrspace(1)> %b
  %next = getelementptr inbounds i8, <2 x ptr addrspace(1)> %chosen, <2 x i64> <i64 8, i64 16>
  %eq = icmp eq <2 x ptr addrspace(1)> %next, %b
  %done = extractelement <2 x i1> %eq, i32 0
  br i1 %done, label %exit, label %header
exit:
  %result = extractelement <2 x ptr addrspace(1)> %next, i64 %idx
  ret ptr addrspace(1) %result, !dbg !6
}

; GC-LABEL: define void @stack(
; GC: "struct-live"(ptr %slot)
; CHECK-LABEL: define void @stack(
; CHECK: alloca <{ ptr addrspace(1), ptr addrspace(1) }>, align 16
; CHECK: icmp ult i32 %idx, 2
; CHECK: icmp eq i32 %idx, 0
; CHECK: icmp eq i32 %idx, 1
; CHECK-COUNT-2: freeze ptr addrspace(1)
; CHECK: store volatile ptr addrspace(1) %{{.*}}, ptr %slot, align 16
; CHECK: store volatile ptr addrspace(1) %{{.*}}, ptr %{{.*}}, align 8
; CHECK: load volatile ptr addrspace(1), ptr %slot, align 16, !invariant.load
; CHECK: load volatile ptr addrspace(1), ptr %{{.*}}, align 8, !invariant.load
; CHECK-COUNT-2: addrspacecast ptr addrspace(1)
; CHECK-COUNT-2: insertelement <2 x ptr>
; CHECK: store <2 x ptr>
define void @stack(ptr %dst, ptr addrspace(1) %p, i32 %idx) gc "cangjie" {
  %slot = alloca <2 x ptr addrspace(1)>, align 16
  %v = insertelement <2 x ptr addrspace(1)> undef, ptr addrspace(1) %p, i32 %idx
  %f = freeze <2 x ptr addrspace(1)> %v
  store volatile <2 x ptr addrspace(1)> %f, ptr %slot, align 16
  call void @collect()
  %r = load volatile <2 x ptr addrspace(1)>, ptr %slot, align 16, !invariant.load !7, !tbaa !8
  %raw = addrspacecast <2 x ptr addrspace(1)> %r to <2 x ptr>
  store <2 x ptr> %raw, ptr %dst
  ret void
}

@obj = addrspace(1) global i8 0

; CHECK-LABEL: define void @casts(
; CHECK-COUNT-2: addrspacecast ptr %{{.*}} to ptr addrspace(1)
; CHECK: select i1 %{{.*}}, ptr addrspace(1) %{{.*}}, ptr addrspace(1) @obj
; CHECK: select i1 %{{.*}}, ptr addrspace(1) %{{.*}}, ptr addrspace(1) null
; CHECK-COUNT-2: getelementptr i8, ptr addrspace(1) @obj, i64 %
; CHECK-COUNT-3: ptrtoint ptr addrspace(1)
; CHECK: insertelement <4 x i64> %{{.*}}, i64 poison, i64 3
; CHECK-COUNT-4: inttoptr i64
; CHECK-COUNT-4: store ptr addrspace(1)
define void @casts(ptr %dest, <2 x ptr> %src, <2 x i1> %mask, <2 x i64> %offsets) gc "cangjie" {
  %v = addrspacecast <2 x ptr> %src to <2 x ptr addrspace(1)>
  %bc = bitcast <2 x ptr addrspace(1)> %v to <2 x ptr addrspace(1)>
  %sel = select <2 x i1> %mask, <2 x ptr addrspace(1)> %bc, <2 x ptr addrspace(1)> <ptr addrspace(1) @obj, ptr addrspace(1) null>
  %offset = getelementptr i8, ptr addrspace(1) @obj, <2 x i64> %offsets
  %wide = shufflevector <2 x ptr addrspace(1)> %sel, <2 x ptr addrspace(1)> %offset, <4 x i32> <i32 3, i32 0, i32 1, i32 poison>
  %bits = ptrtoint <4 x ptr addrspace(1)> %wide to <4 x i64>
  %again = inttoptr <4 x i64> %bits to <4 x ptr addrspace(1)>
  store <4 x ptr addrspace(1)> %again, ptr %dest
  ret void
}

; CHECK-LABEL: define ptr addrspace(1) @single_lane(
; CHECK-NEXT: ret ptr addrspace(1) %p
define ptr addrspace(1) @single_lane(ptr addrspace(1) %p) gc "cangjie" {
  %v = insertelement <1 x ptr addrspace(1)> poison, ptr addrspace(1) %p, i32 0
  %r = bitcast <1 x ptr addrspace(1)> %v to ptr addrspace(1)
  ret ptr addrspace(1) %r
}

; Non-PHI cycles are valid in unreachable blocks.
; CHECK-LABEL: define ptr addrspace(1) @self_cycle(
; CHECK: dead:
; CHECK-NEXT: ret ptr addrspace(1) poison
define ptr addrspace(1) @self_cycle() gc "cangjie" {
  ret ptr addrspace(1) null
dead:
  %v = insertelement <2 x ptr addrspace(1)> poison, ptr addrspace(1) %e, i32 0
  %e = extractelement <2 x ptr addrspace(1)> %v, i32 0
  ret ptr addrspace(1) %e
}

; Replacing either extract first makes the other's tracked replacement itself.
; CHECK-LABEL: define ptr addrspace(1) @mutual_cycle(
; CHECK: dead:
; CHECK-NEXT: ret ptr addrspace(1) poison
define ptr addrspace(1) @mutual_cycle() gc "cangjie" {
  ret ptr addrspace(1) null
dead:
  %v = insertelement <2 x ptr addrspace(1)> poison, ptr addrspace(1) %b, i32 0
  %a = extractelement <2 x ptr addrspace(1)> %v, i32 0
  %w = insertelement <2 x ptr addrspace(1)> poison, ptr addrspace(1) %a, i32 1
  %b = extractelement <2 x ptr addrspace(1)> %w, i32 1
  ret ptr addrspace(1) %a
}

; A wide index must not be truncated to a valid lane.
; CHECK-LABEL: define ptr addrspace(1) @out_of_range(
; CHECK-NEXT: ret ptr addrspace(1) poison
define ptr addrspace(1) @out_of_range(ptr addrspace(1) %p) gc "cangjie" {
  %v = insertelement <2 x ptr addrspace(1)> zeroinitializer, ptr addrspace(1) %p, i64 4294967297
  %r = extractelement <2 x ptr addrspace(1)> %v, i64 0
  ret ptr addrspace(1) %r
}

; CHECK-LABEL: define void @atomic(
; CHECK: load atomic ptr addrspace(1), ptr %p syncscope("singlethread") acquire, align 16
; CHECK: load atomic ptr addrspace(1), ptr %{{.*}} syncscope("singlethread") acquire, align 8
; CHECK: store atomic ptr addrspace(1) %{{.*}}, ptr %p syncscope("singlethread") release, align 16
; CHECK: store atomic ptr addrspace(1) %{{.*}}, ptr %{{.*}} syncscope("singlethread") release, align 8
define void @atomic(ptr %p) gc "cangjie" {
  %v = load atomic <2 x ptr addrspace(1)>, ptr %p syncscope("singlethread") acquire, align 16
  store atomic <2 x ptr addrspace(1)> %v, ptr %p syncscope("singlethread") release, align 16
  ret void
}

; CHECK-LABEL: define void @numeric(
; CHECK: %i = load <4 x i64>
; CHECK: store <4 x i64> %i
; CHECK: %f = load <4 x float>
; CHECK: store <4 x float> %f
define void @numeric(ptr %a, ptr %b) gc "cangjie" {
  %i = load <4 x i64>, ptr %a
  store <4 x i64> %i, ptr %b
  %f = load <4 x float>, ptr %a
  store <4 x float> %f, ptr %b
  ret void
}

; CHECK-LABEL: define void @unmanaged(
; CHECK: %v = load <2 x ptr addrspace(1)>
; CHECK: store <2 x ptr addrspace(1)> %v
define void @unmanaged(ptr %a, ptr %b) {
  %v = load <2 x ptr addrspace(1)>, ptr %a
  store <2 x ptr addrspace(1)> %v, ptr %b
  ret void
}

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "a.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !{})
!4 = distinct !DISubprogram(name: "loop", scope: !1, file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!5 = !DILocalVariable(name: "idx", scope: !4, file: !1, line: 2)
!6 = !DILocation(line: 2, scope: !4)
!7 = !{}
!8 = !{!9, !9, i64 0}
!9 = !{!"refs", !10, i64 0}
!10 = !{!"root"}
!11 = distinct !DISubprogram(name: "pair", scope: !1, file: !1, line: 3, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!12 = !DILocation(line: 4, scope: !11)
