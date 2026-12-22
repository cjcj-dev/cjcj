; RUN: opt -passes='cj-specific-opt<O2>' -S %s | FileCheck %s
; The result PHI must go ahead of the debug records on the instruction after the
; subtype call.
target triple = "x86_64-unknown-linux-gnu"

declare i1 @CJ_MCC_IsSubType(ptr, ptr) #0

define i1 @f(ptr %ti, ptr %super, i64 %n) gc "cangjie" !dbg !4 {
; CHECK-LABEL: define i1 @f(
; CHECK: subtype.cont:
; CHECK-NEXT: %subtype.res = phi i1
; CHECK-NEXT: #dbg_value(i64 %n,
  %r = call i1 @CJ_MCC_IsSubType(ptr %ti, ptr %super), !dbg !6
    #dbg_value(i64 %n, !5, !DIExpression(), !6)
  %x = xor i1 %r, true, !dbg !6
  ret i1 %x, !dbg !6
}

attributes #0 = { "cj-runtime" "gc-leaf-function" }

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "a.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !{})
!4 = distinct !DISubprogram(name: "f", scope: !1, file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!5 = !DILocalVariable(name: "x", scope: !4, file: !1, line: 2)
!6 = !DILocation(line: 2, scope: !4)
