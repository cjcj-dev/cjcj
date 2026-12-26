; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes=cj-fill-metadata -S < %s | FileCheck %s --check-prefix=ATTR
; RUN: opt -load-pass-plugin=%llvmshlibdir/libcjcj-llvm-passes-plugin.so \
; RUN:   -passes='cangjie-o2' -debug-pass-manager -disable-output < %s 2>&1 | \
; RUN:   FileCheck %s --check-prefix=PIPE

target triple = "x86_64-unknown-linux-gnu"

%Pair = type { i64, i64 }

; sret storage is live on normal return but can be dead on an exceptional edge.
; It must never receive dead_on_return.
; ATTR-LABEL: declare void @sret_result(
; ATTR-SAME: ptr dead_on_unwind sret(%Pair)
; ATTR-NOT: dead_on_return
declare void @sret_result(ptr sret(%Pair))

; Metadata query helpers only inspect their pointer arguments and do not retain
; them. LLVM 23 can therefore use captures(none), readonly, and argmem:read.
; ATTR: ; Function Attrs: nofree nosync nounwind willreturn memory(argmem: read)
; ATTR: declare ptr @CJ_MCC_GetObjClass(ptr readonly captures(none))
declare ptr @CJ_MCC_GetObjClass(ptr)

; The type-kind predicates are also read-only metadata queries.
; ATTR: ; Function Attrs: nofree nosync nounwind willreturn memory(argmem: read)
; ATTR: declare i1 @CJ_MCC_IsClass(ptr readonly captures(none))
declare i1 @CJ_MCC_IsClass(ptr)

; Qualified and field-name helpers may write a caller-owned output buffer. They
; must remain conservative rather than inheriting the read-only query contract.
; ATTR-LABEL: declare ptr @CJ_MCC_GetQualifiedName(
; ATTR-SAME: ptr, ptr)
; ATTR-NOT: readonly captures(none)
declare ptr @CJ_MCC_GetQualifiedName(ptr, ptr)

; libc leaf queries receive the same fine-grained contract.
; ATTR: ; Function Attrs: memory(argmem: read)
; ATTR: declare i64 @strlen(ptr readonly captures(none))
declare i64 @strlen(ptr)

; Cangjie allocators allocate fresh, non-zeroed storage. The TypeInfo header at
; offset zero is written by the allocator, so allockind("zeroed") is forbidden.
; Object lowering supplies the final aligned total size in arg 1.
; ATTR: ; Function Attrs: allockind("alloc")
; ATTR: declare noalias ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
; ATTR-SAME: #{{[0-9]+}}
; ATTR-NOT: allockind("alloc,zeroed")
declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)

; Array slow paths use a poison size operand, so they deliberately have no
; allocsize claim while retaining fresh-allocation semantics.
; ATTR: ; Function Attrs: allockind("alloc")
; ATTR: declare noalias ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)
; ATTR-SAME: #{{[0-9]+}}
; ATTR-NOT: allocsize
; ATTR-NOT: allockind("alloc,zeroed")
declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)

; Lowered runtime declarations keep the object size contract.
; ATTR: ; Function Attrs: allockind("alloc") allocsize(1)
; ATTR: declare noalias ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)
; ATTR-SAME: #{{[0-9]+}}
; ATTR-NOT: allockind("alloc,zeroed")
declare ptr addrspace(1) @CJ_MCC_NewObject(ptr, i32)

define void @pipeline_probe() gc "cangjie" {
entry:
  ret void
}

; MergeFunctions is explicitly enabled for the Cangjie pipeline before GC
; safepoints are placed. HotColdSplitting is deliberately excluded because
; CodeExtractor cannot safely outline Cangjie GC regions.
; PIPE: Running pass: AggressiveInstCombinePass
; PIPE: Running pass: LoopVectorizePass
; PIPE: Running pass: SLPVectorizerPass
; PIPE-NOT: Running pass: HotColdSplittingPass
; PIPE: Running pass: MergeFunctionsPass
