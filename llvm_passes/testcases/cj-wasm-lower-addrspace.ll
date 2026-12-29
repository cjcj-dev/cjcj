; RUN: opt -passes=cj-wasm-roots,cj-wasm-lower-addrspace,verify -S %s | FileCheck %s --implicit-check-not=addrspacecast
; RUN: opt -passes=cj-wasm-roots,cj-wasm-lower-addrspace %s | llvm-extract -func=maybe_local_struct_barrier -func=read_coexists -func=cas_coexists -func=non_barrier_runtime -func=static_read_cross_block_gep | llc -mtriple=wasm32-unknown-wasi -O2 -filetype=obj -o /dev/null
; RUN: opt -passes=cj-wasm-roots,cj-wasm-lower-addrspace %s | llvm-extract -func=gep_i64_index_global | llc -mtriple=wasm32-unknown-wasi -O0 -filetype=obj -o /dev/null
; RUN: opt -mtriple=x86_64-unknown-linux-gnu -passes=cj-wasm-lower-addrspace,verify -S %s | FileCheck %s --check-prefix=NATIVE
; RUN: opt -passes=cangjie-o2 -debug-pass-manager -disable-output %s 2>&1 | FileCheck %s --check-prefix=ORDER
;
; The Wasm backend reserves addrspace(1) for Wasm globals and locals, so managed
; pointers become plain pointers once their roots are published.
;
; ORDER: Running pass: CJWasmRootsPass
; ORDER-NOT: Running pass
; ORDER: Running pass: CJWasmLowerAddrSpacePass
;
; NATIVE: @casted = global ptr addrspace(1) addrspacecast (ptr @plain to ptr addrspace(1))
; NATIVE: define ptr addrspace(1) @memory(ptr addrspace(1) %obj, ptr addrspace(1) %val)
; NATIVE: load ptr addrspace(1), ptr addrspace(1) %field
; NATIVE: addrspacecast ptr %raw to ptr addrspace(1)

; CHECK: %[[BOX:Box[.0-9]*]] = type { i32, ptr }
; CHECK: $comdat_fn = comdat any
; CHECK: @slot = global ptr null
; CHECK: @casted = global ptr @plain
; CHECK: @table = constant { ptr, [2 x ptr] } { ptr @signature, [2 x ptr] [ptr getelementptr (i8, ptr @plain, i32 4), ptr null] }
; CHECK: @blocks = global ptr blockaddress(@branches, %left)
; CHECK: @wasm_global = external addrspace(1) global i32
; CHECK: @wasm_ref = external addrspace(1) global ptr addrspace(10)
; CHECK: @alias = alias ptr, ptr @slot
; CHECK: declare ptr @make(i32) gc "cangjie"
; CHECK: declare void @fill(ptr sret(%[[BOX]]), ptr) gc "cangjie"
; CHECK: declare ptr @CJ_MCC_ReadRefField(ptr, ptr)
; CHECK: declare i1 @CJ_MCC_AtomicCompareAndSwapReference(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32, i32)
; CHECK: declare void @CJ_MCC_ThrowException(ptr)
; CHECK: declare void @CJ_MCC_ReleaseRawData({ ptr, i32 })

target datalayout = "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20"
target triple = "wasm32-unknown-wasi"

%Box = type { i32, ptr addrspace(1) }

$comdat_fn = comdat any

@plain = global i32 7
@const_bytes = constant [62 x i8] zeroinitializer
@slot = global ptr addrspace(1) null
@casted = global ptr addrspace(1) addrspacecast (ptr @plain to ptr addrspace(1))
@table = constant { ptr, [2 x ptr addrspace(1)] } { ptr @signature, [2 x ptr addrspace(1)] [ptr addrspace(1) getelementptr (i8, ptr addrspace(1) addrspacecast (ptr @plain to ptr addrspace(1)), i32 4), ptr addrspace(1) null] }
@blocks = global ptr blockaddress(@branches, %left)
@alias = alias ptr addrspace(1), ptr @slot
@wasm_global = external addrspace(1) global i32
@wasm_ref = external addrspace(1) global ptr addrspace(10)

declare void @collect() gc "cangjie"
declare ptr addrspace(1) @make(i32) gc "cangjie"
declare void @fill(ptr sret(%Box), ptr addrspace(1)) gc "cangjie"
declare i32 @personality(...)
declare void @CJ_MCC_WriteRefField(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1))
declare ptr addrspace(1) @CJ_MCC_ReadRefField(ptr addrspace(1), ptr addrspace(1))
declare i1 @CJ_MCC_AtomicCompareAndSwapReference(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32, i32)
declare void @CJ_MCC_ThrowException(ptr addrspace(1))
declare void @CJ_MCC_ReleaseRawData({ ptr addrspace(1), i32 })
declare void @llvm.memcpy.p1.p0.i32(ptr addrspace(1), ptr, i32, i1)
declare void @llvm.memmove.p1.p1.i32(ptr addrspace(1), ptr addrspace(1), i32, i1)
declare void @llvm.memset.p1.i32(ptr addrspace(1), i8, i32, i1)
declare void @llvm.cj.gcwrite.ref(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)
declare ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1), ptr addrspace(1))
declare void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1), ptr addrspace(1), ptr, i32)
declare i1 @llvm.cj.atomic.compare.swap(ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32, i32)
declare void @llvm.cj.maybe.local.write.struct.p0.i32(ptr addrspace(1), ptr addrspace(1), ptr, i32)
; An unused declaration with a fixed managed signature is harmless.
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)

; CHECK-LABEL: define ptr @memory(ptr %obj, ptr %val)
; CHECK-NEXT: %field = getelementptr inbounds %[[BOX]], ptr %obj, i32 0, i32 1
; CHECK-NEXT: %old = load ptr, ptr %field, align 4
; CHECK-NEXT: store ptr %val, ptr %field, align 4
; CHECK-NEXT: store atomic i32 1, ptr %obj seq_cst, align 4
; CHECK-NEXT: %rmw = atomicrmw add ptr %obj, i32 1 seq_cst, align 4
; CHECK-NEXT: %xchg = cmpxchg ptr %field, ptr null, ptr %val seq_cst seq_cst, align 4
; CHECK-NEXT: %won = extractvalue { ptr, i1 } %xchg, 0
; CHECK-NEXT: %same = icmp eq ptr %won, null
; CHECK-NEXT: %pick = select i1 %same, ptr %old, ptr %won
; CHECK-NEXT: ret ptr %pick
define ptr addrspace(1) @memory(ptr addrspace(1) %obj, ptr addrspace(1) %val) {
  %field = getelementptr inbounds %Box, ptr addrspace(1) %obj, i32 0, i32 1
  %old = load ptr addrspace(1), ptr addrspace(1) %field, align 4
  store ptr addrspace(1) %val, ptr addrspace(1) %field, align 4
  store atomic i32 1, ptr addrspace(1) %obj seq_cst, align 4
  %rmw = atomicrmw add ptr addrspace(1) %obj, i32 1 seq_cst, align 4
  %xchg = cmpxchg ptr addrspace(1) %field, ptr addrspace(1) null, ptr addrspace(1) %val seq_cst seq_cst, align 4
  %won = extractvalue { ptr addrspace(1), i1 } %xchg, 0
  %same = icmp eq ptr addrspace(1) %won, null
  %pick = select i1 %same, ptr addrspace(1) %old, ptr addrspace(1) %won
  ret ptr addrspace(1) %pick
}

; CHECK-LABEL: define ptr @branches(i1 %c, ptr %a)
; CHECK: %p = phi ptr [ %a, %0 ], [ @plain, %left ]
; CHECK-NEXT: ret ptr %p
define ptr addrspace(1) @branches(i1 %c, ptr addrspace(1) %a) {
  br i1 %c, label %left, label %right
left:
  br label %right
right:
  %p = phi ptr addrspace(1) [ %a, %0 ], [ addrspacecast (ptr @plain to ptr addrspace(1)), %left ]
  ret ptr addrspace(1) %p
}

; CHECK-LABEL: define i32 @casts(ptr %raw)
; CHECK-NEXT: %v = load i32, ptr %raw, align 4
define i32 @casts(ptr %raw) {
  %managed = addrspacecast ptr %raw to ptr addrspace(1)
  %back = addrspacecast ptr addrspace(1) %managed to ptr
  %again = addrspacecast ptr %back to ptr addrspace(1)
  %v = load i32, ptr addrspace(1) %again, align 4
  ret i32 %v
}

; CHECK-LABEL: define void @transfers(ptr %dst, ptr %src, i32 %n)
; CHECK-NEXT: call void @llvm.memcpy.p0.p0.i32(ptr align 4 %dst, ptr align 4 %src, i32 8, i1 false)
; CHECK-NEXT: call void @llvm.memcpy.p0.p0.i32(ptr %dst, ptr %src, i32 %n, i1 false)
; CHECK-NEXT: call void @llvm.memmove.p0.p0.i32(ptr %dst, ptr %dst, i32 %n, i1 false)
; CHECK-NEXT: call void @llvm.memset.p0.i32(ptr %dst, i8 0, i32 %n, i1 false)
define void @transfers(ptr addrspace(1) %dst, ptr %src, i32 %n) {
  call void @llvm.memcpy.p1.p0.i32(ptr addrspace(1) align 4 %dst, ptr align 4 %src, i32 8, i1 false)
  call void @llvm.memcpy.p1.p0.i32(ptr addrspace(1) %dst, ptr %src, i32 %n, i1 false)
  call void @llvm.memmove.p1.p1.i32(ptr addrspace(1) %dst, ptr addrspace(1) %dst, i32 %n, i1 false)
  call void @llvm.memset.p1.i32(ptr addrspace(1) %dst, i8 0, i32 %n, i1 false)
  ret void
}

; CHECK-LABEL: define linkonce_odr ptr @comdat_fn(ptr returned %p)
; CHECK-SAME: comdat {
; CHECK-NEXT: ret ptr %p
define linkonce_odr ptr addrspace(1) @comdat_fn(ptr addrspace(1) returned %p) comdat {
  ret ptr addrspace(1) %p
}

; CHECK-LABEL: define void @signature(
; CHECK-SAME: ptr sret(%[[BOX]]) %out, ptr %arg, ptr %fn)
; CHECK: call void @fill(ptr sret(%[[BOX]]) %out, ptr %arg)
; CHECK: %r = call ptr %fn(ptr %arg, ptr null)
; CHECK-NEXT: store ptr %r, ptr @slot, align 4
define void @signature(ptr sret(%Box) %out, ptr addrspace(1) %arg, ptr %fn) {
  call void @fill(ptr sret(%Box) %out, ptr addrspace(1) %arg)
  %r = call ptr addrspace(1) %fn(ptr addrspace(1) %arg, ptr addrspace(1) null)
  store ptr addrspace(1) %r, ptr @slot, align 4
  ret void
}

; The shadow frame still publishes the reference that is live over the invoke.
; CHECK-LABEL: define i32 @roots(ptr %obj)
; CHECK-SAME: gc "cangjie" personality ptr @personality
; CHECK: %wasm.root.frame = alloca { ptr, ptr, i32, [1 x ptr] }
; CHECK: %tmp = call ptr @make(i32 1)
; CHECK: store ptr %tmp, ptr %{{.*}}, align 4
; CHECK: invoke void @collect()
; CHECK: %v = load i32, ptr %tmp, align 4
; CHECK: %lp = landingpad { ptr, i32 }
; CHECK-NEXT: catch ptr null
; CHECK: %w = load i32, ptr %tmp, align 4
define i32 @roots(ptr addrspace(1) %obj) gc "cangjie" personality ptr @personality {
  %tmp = call ptr addrspace(1) @make(i32 1)
  invoke void @collect() to label %ok unwind label %pad
ok:
  %v = load i32, ptr addrspace(1) %tmp, align 4
  ret i32 %v
pad:
  %lp = landingpad { ptr, i32 } catch ptr null
  %w = load i32, ptr addrspace(1) %tmp, align 4
  ret i32 %w
}

; Write barrier intrinsics keep their managed signature with integer bridges,
; while pointer-returning read barriers lower directly to plain addrspace(0)
; runtime calls so CodeGenPrepare cannot synthesize addrspacecast[1 -> 0].
; CHECK-LABEL: define ptr @barriers(ptr %obj, ptr %val)
; CHECK: %[[INT:[0-9]+]] = ptrtoint ptr %val to i32
; CHECK-NEXT: %[[VAL:[0-9]+]] = inttoptr i32 %[[INT]] to ptr addrspace(1)
; CHECK: @llvm.cj.gcwrite.ref(ptr addrspace(1) %[[VAL]], ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}})
; CHECK: call void @CJ_MCC_WriteRefField(ptr addrspace(1) null, ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}})
; CHECK: %r = call ptr @CJ_MCC_ReadRefField(ptr %obj, ptr %obj)
; CHECK-NEXT: %same = icmp eq ptr %r, null
; CHECK-NEXT: select i1 %same, ptr %val, ptr %r
define ptr addrspace(1) @barriers(ptr addrspace(1) %obj, ptr addrspace(1) %val) gc "cangjie" {
  call void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...) @llvm.cj.gcwrite.ref(ptr addrspace(1) %val, ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  call void @CJ_MCC_WriteRefField(ptr addrspace(1) null, ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  %r = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %obj, ptr addrspace(1) %obj)
  %same = icmp eq ptr addrspace(1) %r, null
  %pick = select i1 %same, ptr addrspace(1) %val, ptr addrspace(1) %r
  ret ptr addrspace(1) %pick
}

; The plain source is passed as a managed pointer, or the code generator would
; insert an address space cast. AggType keeps the managed fields that the lowered
; alloca no longer shows.
; CHECK-LABEL: define void @struct_barrier(ptr %obj)
; CHECK-NEXT: %tmp = alloca %[[BOX]], align 4
; CHECK: %[[INT:[0-9]+]] = ptrtoint ptr %tmp to i32
; CHECK-NEXT: %[[SRC:[0-9]+]] = inttoptr i32 %[[INT]] to ptr addrspace(1)
; CHECK-NEXT: call void @llvm.cj.gcwrite.struct.p1.i32({{.*}}, ptr addrspace(1) %[[SRC]], i32 8), !AggType ![[AGG:[0-9]+]]
define void @struct_barrier(ptr addrspace(1) %obj) gc "cangjie" {
  %tmp = alloca %Box, align 4
  call void @llvm.cj.gcwrite.struct.p0.i32(ptr addrspace(1) %obj, ptr addrspace(1) %obj, ptr %tmp, i32 8)
  ret void
}

; CHECK-LABEL: define void @maybe_local_struct_barrier(ptr %obj)
; CHECK: %[[INT:[0-9]+]] = ptrtoint ptr %tmp to i32
; CHECK-NEXT: %[[SRC:[0-9]+]] = inttoptr i32 %[[INT]] to ptr addrspace(1)
; CHECK-NEXT: call void @llvm.cj.maybe.local.write.struct.p1.i32({{.*}}, ptr addrspace(1) %[[SRC]], i32 8), !AggType ![[AGG]]
define void @maybe_local_struct_barrier(ptr addrspace(1) %obj) gc "cangjie" {
  %tmp = alloca %Box, align 4
  call void @llvm.cj.maybe.local.write.struct.p0.i32(ptr addrspace(1) %obj, ptr addrspace(1) %obj, ptr %tmp, i32 8)
  ret void
}

; Bundle operands are not parameters and need no managed type.
; CHECK-LABEL: define void @barrier_bundle()
; CHECK: call void @CJ_MCC_WriteRefField(ptr addrspace(1) {{.*}}) [ "test"(ptr @plain) ]
define void @barrier_bundle() {
  call void @CJ_MCC_WriteRefField(ptr addrspace(1) null, ptr addrspace(1) null, ptr addrspace(1) null) [ "test"(ptr addrspace(1) addrspacecast (ptr @plain to ptr addrspace(1))) ]
  ret void
}

; Direct calls and lowered read barrier intrinsics share the same plain
; addrspace(0) runtime declaration.
; CHECK-LABEL: define ptr @read_coexists(ptr %obj, ptr %field)
; CHECK: %direct = call ptr @CJ_MCC_ReadRefField(ptr %obj, ptr %field)
; CHECK-NOT: {{ptrtoint|inttoptr}}
; CHECK: %read = call ptr @CJ_MCC_ReadRefField(ptr %direct, ptr %field)
; CHECK: ret ptr %read
define ptr addrspace(1) @read_coexists(ptr addrspace(1) %obj, ptr addrspace(1) %field) gc "cangjie" {
  %direct = call ptr addrspace(1) @CJ_MCC_ReadRefField(ptr addrspace(1) %obj, ptr addrspace(1) %field)
  %read = call ptr addrspace(1) @llvm.cj.gcread.ref(ptr addrspace(1) %direct, ptr addrspace(1) %field)
  ret ptr addrspace(1) %read
}

; Cross-block GEPs on a static read barrier result must not leave a managed
; pointer that CodeGenPrepare can rewrite into addrspacecast[1 -> 0] at -O2.
; CHECK-LABEL: define i64 @static_read_cross_block_gep(i1 %cond)
; CHECK: %base = call ptr @CJ_MCC_ReadStaticRef(ptr nonnull @slot)
; CHECK-NOT: {{ptrtoint|inttoptr}}
; CHECK: %field = getelementptr i8, ptr %base, i32 64
define i64 @static_read_cross_block_gep(i1 %cond) gc "cangjie" {
entry:
  %base = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr nonnull @slot)
  br i1 %cond, label %load_bb, label %exit
load_bb:
  %field = getelementptr i8, ptr addrspace(1) %base, i32 64
  %val = load i64, ptr addrspace(1) %field, align 1
  ret i64 %val
exit:
  ret i64 0
}

; Non-i32 scalar GEP indices on wasm32 must be canonicalized to i32 so
; WebAssemblyFastISel (-O0) never folds an i64 register directly into
; i32.load8_u with a global symbol offset.
; CHECK-LABEL: define i8 @gep_i64_index_global(i64 %idx)
; CHECK-NEXT: %[[IDX32:[0-9]+]] = trunc i64 %idx to i32
; CHECK-NEXT: %p = getelementptr inbounds [62 x i8], ptr @const_bytes, i32 0, i32 %[[IDX32]]
; CHECK-NEXT: %v = load i8, ptr %p, align 1
; CHECK-NEXT: ret i8 %v
define i8 @gep_i64_index_global(i64 %idx) {
  %p = getelementptr inbounds [62 x i8], ptr @const_bytes, i32 0, i64 %idx
  %v = load i8, ptr %p, align 1
  ret i8 %v
}

; CHECK-LABEL: define i1 @cas_coexists(ptr %old, ptr %new, ptr %obj, ptr %field)
; CHECK: %direct = call i1 @CJ_MCC_AtomicCompareAndSwapReference(ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, i32 5, i32 5)
; CHECK: %swap = call i1 @llvm.cj.atomic.compare.swap(ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, ptr addrspace(1) %{{[0-9]+}}, i32 5, i32 5)
define i1 @cas_coexists(ptr addrspace(1) %old, ptr addrspace(1) %new, ptr addrspace(1) %obj, ptr addrspace(1) %field) gc "cangjie" {
  %direct = call i1 @CJ_MCC_AtomicCompareAndSwapReference(ptr addrspace(1) %old, ptr addrspace(1) %new, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 5, i32 5)
  %swap = call i1 @llvm.cj.atomic.compare.swap(ptr addrspace(1) %old, ptr addrspace(1) %new, ptr addrspace(1) %obj, ptr addrspace(1) %field, i32 5, i32 5)
  %both = and i1 %direct, %swap
  ret i1 %both
}

; Other runtime functions are lowered like any function, aggregates included.
; CHECK-LABEL: define void @non_barrier_runtime(ptr %obj, { ptr, i32 } %raw)
; CHECK-NOT: {{ptrtoint|inttoptr}}
; CHECK: call void @CJ_MCC_ThrowException(ptr %obj)
; CHECK-NOT: {{ptrtoint|inttoptr}}
; CHECK: call void @CJ_MCC_ReleaseRawData({ ptr, i32 } %raw)
; CHECK-NOT: {{ptrtoint|inttoptr}}
; CHECK: ret void
define void @non_barrier_runtime(ptr addrspace(1) %obj, { ptr addrspace(1), i32 } %raw) {
  call void @CJ_MCC_ThrowException(ptr addrspace(1) %obj)
  call void @CJ_MCC_ReleaseRawData({ ptr addrspace(1), i32 } %raw)
  ret void
}

; Wasm globals and reference types keep their address space.
; CHECK-LABEL: define i32 @wasm_vars(ptr addrspace(10) %ref)
; CHECK-NEXT: store ptr addrspace(10) %ref, ptr addrspace(1) @wasm_ref, align 1
; CHECK-NEXT: load i32, ptr addrspace(1) @wasm_global, align 4
define i32 @wasm_vars(ptr addrspace(10) %ref) {
  store ptr addrspace(10) %ref, ptr addrspace(1) @wasm_ref, align 1
  %v = load i32, ptr addrspace(1) @wasm_global, align 4
  ret i32 %v
}

; CHECK-LABEL: define void @debug(ptr %arg, ptr %raw)
; CHECK-NEXT: #dbg_value(ptr %arg,
; CHECK-NEXT: #dbg_value(ptr %raw,
; CHECK-NEXT: #dbg_value(ptr null,
; CHECK-NEXT: ret void
; CHECK: ![[AGG]] = !{%Box undef}
define void @debug(ptr addrspace(1) %arg, ptr %raw) !dbg !5 {
    #dbg_value(ptr addrspace(1) %arg, !8, !DIExpression(), !10)
  %cast = addrspacecast ptr %raw to ptr addrspace(1), !dbg !10
    #dbg_value(ptr addrspace(1) %cast, !8, !DIExpression(), !10)
    #dbg_value(ptr addrspace(1) null, !8, !DIExpression(), !10)
  ret void, !dbg !10
}

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "a.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !4)
!4 = !{}
!5 = distinct !DISubprogram(name: "debug", file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition, retainedNodes: !7)
!6 = !DIBasicType(name: "int", size: 32, encoding: DW_ATE_signed)
!7 = !{!8}
!8 = !DILocalVariable(name: "v", scope: !5, file: !1, line: 1, type: !6)
!10 = !DILocation(line: 2, scope: !5)
