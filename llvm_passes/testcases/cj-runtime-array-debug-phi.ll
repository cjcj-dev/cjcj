; RUN: opt -passes=cj-runtime-lowering -S %s | FileCheck %s
; The PHI joining the fast and slow array allocations must go ahead of the debug
; records on the instruction after the allocation.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%ArrayLayout.Int64 = type { i64, [0 x i64] }

@A.ti = global %TypeInfo { ptr null, i8 -126, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 0, i16 0, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null, ptr null }, !RelatedType !7

declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)
declare void @use(ptr addrspace(1))

define void @f(i64 %n) gc "cangjie" !dbg !4 {
; CHECK-LABEL: define void @f(
; CHECK: %array.result = phi ptr addrspace(1)
; CHECK-NEXT: #dbg_value(i64 %n,
  %a = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @A.ti, i64 %n, i64 8), !dbg !6
    #dbg_value(i64 %n, !5, !DIExpression(), !6)
  call void @use(ptr addrspace(1) %a), !dbg !6
  ret void, !dbg !6
}

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "a.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !{})
!4 = distinct !DISubprogram(name: "f", scope: !1, file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!5 = !DILocalVariable(name: "x", scope: !4, file: !1, line: 2)
!6 = !DILocation(line: 2, scope: !4)
!7 = !{%ArrayLayout.Int64 undef}
