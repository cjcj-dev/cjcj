; RUN: opt -passes=cj-barrier-opt -S %s | FileCheck %s
; The PHI merging forwarded static values must go ahead of the join's debug
; records.
target triple = "x86_64-unknown-linux-gnu"

@slot = internal global ptr addrspace(1) null

declare void @llvm.cj.gcwrite.static.ref(ptr addrspace(1), ptr)
declare ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr)

define ptr addrspace(1) @f(i1 %c, i64 %n, ptr addrspace(1) %a, ptr addrspace(1) %b) gc "cangjie" !dbg !4 {
; CHECK-LABEL: @f(
; CHECK: join:
; CHECK-NEXT: %cj.static.phi = phi ptr addrspace(1)
; CHECK-NEXT: #dbg_value(i64 %n,
entry:
  br i1 %c, label %left, label %right
left:
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %a, ptr @slot)
  br label %join
right:
  call void @llvm.cj.gcwrite.static.ref(ptr addrspace(1) %b, ptr @slot)
  br label %join
join:
    #dbg_value(i64 %n, !5, !DIExpression(), !6)
  %v = call ptr addrspace(1) @llvm.cj.gcread.static.ref(ptr @slot), !dbg !6
  ret ptr addrspace(1) %v, !dbg !6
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
