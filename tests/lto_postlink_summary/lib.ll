; Empty-summary `opt` runs must keep the textual alias fallback (which enables
; SLP at O2/O3/Os/Oz) and distinguish regular LTO from ThinLTO pipelines.
;
; EMPTY-FULL-O01: Running pass: CJScalarizeGCPtrVectors
; EMPTY-FULL-O01: Running pass: WholeProgramDevirtPass
; EMPTY-FULL-O01-NOT: Running pass: SLPVectorizerPass
; EMPTY-FULL-O01: Running pass: CJRewriteStatepoint
;
; EMPTY-FULL-O23: Running pass: CJScalarizeGCPtrVectors
; EMPTY-FULL-O23: Running pass: WholeProgramDevirtPass
; EMPTY-FULL-O23: Running pass: SLPVectorizerPass
; EMPTY-FULL-O23: Running pass: CJRewriteStatepoint
;
; EMPTY-THIN-O01: Running pass: CJScalarizeGCPtrVectors
; EMPTY-THIN-O01-NOT: Running pass: WholeProgramDevirtPass
; EMPTY-THIN-O01-NOT: Running pass: SLPVectorizerPass
; EMPTY-THIN-O01: Running pass: CJRewriteStatepoint
;
; EMPTY-THIN-O23: Running pass: CJScalarizeGCPtrVectors
; EMPTY-THIN-O23-NOT: Running pass: WholeProgramDevirtPass
; EMPTY-THIN-O23: Running pass: SLPVectorizerPass
; EMPTY-THIN-O23: Running pass: CJRewriteStatepoint
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@vtable = constant [1 x ptr] [ptr @impl], !type !0

define i32 @impl(ptr %self, i32 %x) noinline {
  %r = mul i32 %x, 7
  ret i32 %r
}

!0 = !{i64 0, !"shape"}
