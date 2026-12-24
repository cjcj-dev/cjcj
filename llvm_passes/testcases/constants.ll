; RUN: opt -S -passes=cj-scalarize-gc-vectors,cj-rewrite-statepoint,verify < %s | FileCheck %s

target datalayout = "e-ni:1:6"

; constants don't get relocated.
@G = addrspace(1) global i8 5

declare void @foo()

define i8 @test() gc "cangjie" {
; CHECK-LABEL: @test
; CHECK: gc.statepoint
; CHECK-NEXT: load i8, ptr addrspace(1) inttoptr (i64 15 to ptr addrspace(1))
; Mostly just here to show reasonable code test can come from.
entry:
  call void @foo() [ "deopt"() ]
  %res = load i8, ptr addrspace(1) inttoptr (i64 15 to ptr addrspace(1))
  ret i8 %res
}

define i8 @test2(ptr addrspace(1) %p) gc "cangjie" {
; CHECK-LABEL: @test2
; CHECK: gc.statepoint
; CHECK-NEXT: gc.relocate
; CHECK-NEXT: icmp
; Globals don't move and thus don't get relocated
entry:
  call void @foo() [ "deopt"() ]
  %cmp = icmp eq ptr addrspace(1) %p, null
  br i1 %cmp, label %taken, label %not_taken

taken:                                            ; preds = %not_taken, %entry
  ret i8 0

not_taken:                                        ; preds = %entry
  %cmp2 = icmp ne ptr addrspace(1) %p, null
  br i1 %cmp2, label %taken, label %dead

dead:                                             ; preds = %not_taken
  %addr = getelementptr i8, ptr addrspace(1) %p, i32 15
  %res = load i8, ptr addrspace(1) %addr
  ret i8 %res
}

define i8 @test3(i1 %always_true) gc "cangjie" {
; CHECK-LABEL: @test3
; CHECK: gc.statepoint
; CHECK-NEXT: load i8, ptr addrspace(1) @G
entry:
  call void @foo() [ "deopt"() ]
  %res = load i8, ptr addrspace(1) @G, align 1
  ret i8 %res
}

; Even for source languages without constant references, we can
; see constants can show up along paths where the value is dead.
; This is particular relevant when computing bases of PHIs.
define ptr addrspace(1) @test4(ptr addrspace(1) %p) gc "cangjie" {
; CHECK-LABEL: @test4
entry:
  %is_null = icmp eq ptr addrspace(1) %p, null
  br i1 %is_null, label %split, label %join

split:
  call void @foo()
  %arg_value_addr.i = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  br label %join

join:
; CHECK-LABEL: join
; CHECK: %addr2.base =
  %addr2 = phi ptr addrspace(1) [ %arg_value_addr.i, %split ], [ inttoptr (i64 8 to ptr addrspace(1)), %entry ]
  ;; NOTE: This particular example can be jump-threaded, but in general,
  ;; we can't, and have to deal with the resulting IR.
  br i1 %is_null, label %early-exit, label %use

early-exit:
  ret ptr addrspace(1) null

use:
; CHECK-LABEL: use:
; CHECK: gc.statepoint
; CHECK: gc.relocate
  call void @foo()
  %res = load ptr addrspace(1), ptr addrspace(1) %addr2, align 1
  ret ptr addrspace(1) %res
}

; Globals don't move and thus don't get relocated
define ptr addrspace(1) @test5(i1 %always_true) gc "cangjie" {
; CHECK-LABEL: @test5
; CHECK: gc.statepoint
; CHECK-NEXT: ret ptr addrspace(1) @G
entry:
  call void @foo()
  %res = extractelement <2 x ptr addrspace(1)> <ptr addrspace(1) @G, ptr addrspace(1) @G>, i32 0
  ret ptr addrspace(1) %res
}

define ptr addrspace(1) @test6(i64 %arg) gc "cangjie" {
entry:
  ; Don't fail any assertions and don't record null as a live value
  ; CHECK-LABEL: test6
  ; CHECK: gc.statepoint
  ; CHECK-NOT: call {{.*}}gc.relocate
  %load_addr = getelementptr i8, ptr addrspace(1) null, i64 %arg
  call void @foo() [ "deopt"() ]
  ret ptr addrspace(1) %load_addr
}

define ptr addrspace(1) @test7(i64 %arg) gc "cangjie" {
entry:
  ; Same as test6 but use a non-null constant.
  ; CHECK-LABEL: test7
  ; CHECK: gc.statepoint
  ; CHECK-NOT: call {{.*}}gc.relocate
  %load_addr = getelementptr i8, ptr addrspace(1) inttoptr (i64 15 to ptr addrspace(1)), i64 %arg
  call void @foo() [ "deopt"() ]
  ret ptr addrspace(1) %load_addr
}

define i8 @test8(ptr addrspace(1) %p) gc "cangjie" !dbg !4 {
; Checks that base( phi(gep null, oop) ) = phi(null, base(oop)) and that we
; correctly relocate this value
; CHECK-LABEL: @test8
entry:
  %is_null = icmp eq ptr addrspace(1) %p, null
  br i1 %is_null, label %null.crit-edge, label %not-null

not-null:
  %load_addr = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  br label %join

null.crit-edge:
  %load_addr.const = getelementptr inbounds i8, ptr addrspace(1) null, i64 8
  br label %join

join:
  %addr = phi ptr addrspace(1) [ %load_addr, %not-null ], [%load_addr.const, %null.crit-edge]
    #dbg_value(i1 %is_null, !5, !DIExpression(), !6)
  ; CHECK: %addr.base = phi ptr addrspace(1)
  ; CHECK-DAG: [ %p, %not-null ]
  ; CHECK-DAG: [ null, %null.crit-edge ]
  ; CHECK-NEXT: %addr = phi ptr addrspace(1)
  ; CHECK-NEXT: #dbg_value(i1 %is_null,
  ; CHECK: gc.statepoint
  call void @foo() [ "deopt"() ]
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr.base)
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr)
  br i1 %is_null, label %early-exit, label %use

early-exit:
  ret i8 0

use:
  %res = load i8, ptr addrspace(1) %addr, align 1
  ret i8 %res
}

define i8 @test9(ptr addrspace(1) %p) gc "cangjie" {
; Checks that base( phi(inttoptr, oop) ) = phi(null, base(oop)) and that we
; correctly relocate this value
; CHECK-LABEL: @test9
entry:
  %is_null = icmp eq ptr addrspace(1) %p, null
  br i1 %is_null, label %null.crit-edge, label %not-null

not-null:
  %load_addr = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  br label %join

null.crit-edge:
  br label %join

join:
  %addr = phi ptr addrspace(1) [ %load_addr, %not-null ], [inttoptr (i64 8 to ptr addrspace(1)), %null.crit-edge]
  ; CHECK: %addr.base = phi ptr addrspace(1)
  ; CHECK-DAG: [ %p, %not-null ]
  ; CHECK-DAG: [ null, %null.crit-edge ]
  ; CHECK: gc.statepoint
  call void @foo() [ "deopt"() ]
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr.base)
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr)
  br i1 %is_null, label %early-exit, label %use

early-exit:
  ret i8 0

use:
  %res = load i8, ptr addrspace(1) %addr, align 1
  ret i8 %res
}

define i8 @test10(ptr addrspace(1) %p) gc "cangjie" {
; Checks that base( phi(const gep, oop) ) = phi(null, base(oop)) and that we
; correctly relocate this value
; CHECK-LABEL: @test10
entry:
  %is_null = icmp eq ptr addrspace(1) %p, null
  br i1 %is_null, label %null.crit-edge, label %not-null

not-null:
  %load_addr = getelementptr inbounds i8, ptr addrspace(1) %p, i64 8
  br label %join

null.crit-edge:
  br label %join

join:
  %addr = phi ptr addrspace(1) [ %load_addr, %not-null ], [getelementptr (i8, ptr addrspace(1) null, i64 8), %null.crit-edge]
  ; CHECK: %addr.base = phi ptr addrspace(1)
  ; CHECK-DAG: [ %p, %not-null ]
  ; CHECK-DAG: [ null, %null.crit-edge ]
  ; CHECK: gc.statepoint
  call void @foo() [ "deopt"() ]
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr.base)
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}(%addr.base, %addr)
  br i1 %is_null, label %early-exit, label %use

early-exit:
  ret i8 0

use:
  %res = load i8, ptr addrspace(1) %addr, align 1
  ret i8 %res
}

define ptr addrspace(1) @test11(i1 %c) gc "cangjie" {
; CHECK-LABEL: @test11
; Checks that base( select(const1, const2) ) == null and that we don't record
; such value in the oop map
entry:
  %val = select i1 %c, ptr addrspace(1) inttoptr (i64 8 to ptr addrspace(1)), ptr addrspace(1) inttoptr (i64 15 to ptr addrspace(1))
  ; CHECK: gc.statepoint
  ; CHECK-NOT: call {{.*}}gc.relocate
  call void @foo() [ "deopt"() ]
  ret ptr addrspace(1) %val
}


; Keep GC vectors local. The scalarizer lowers both lanes before rewriting.
define void @test12(i1 %c, ptr %out) gc "cangjie" {
; CHECK-LABEL: @test12
; Same as test11 but with vectors
entry:
  %val = select i1 %c, <2 x ptr addrspace(1)> <ptr addrspace(1) inttoptr (i64 5 to ptr addrspace(1)),
                                                ptr addrspace(1) inttoptr (i64 15 to ptr addrspace(1))>,
                       <2 x ptr addrspace(1)> <ptr addrspace(1) inttoptr (i64 30 to ptr addrspace(1)),
                                                ptr addrspace(1) inttoptr (i64 60 to ptr addrspace(1))>
  ; CHECK: gc.statepoint
  ; CHECK-NOT: call {{.*}}gc.relocate
  ; CHECK-COUNT-2: store ptr addrspace(1)
  call void @foo() [ "deopt"() ]
  store <2 x ptr addrspace(1)> %val, ptr %out
  ret void
}

define void @test13(i1 %c, ptr %in, ptr %out) gc "cangjie" {
; CHECK-LABEL: @test13
; Similar to test8, test9 and test10 but with vectors
entry:
  %ptr = load <2 x ptr addrspace(1)>, ptr %in
  %val = select i1 %c, <2 x ptr addrspace(1)> %ptr,
                       <2 x ptr addrspace(1)> <ptr addrspace(1) inttoptr (i64 30 to ptr addrspace(1)), ptr addrspace(1) inttoptr (i64 60 to ptr addrspace(1))>
  ; CHECK: [[BASE0:%[^ ]+]] = select i1 %c, ptr addrspace(1) %ptr.lane, ptr addrspace(1) null, !is_base_value
  ; CHECK: [[VAL0:%[^ ]+]] = select i1 %c, ptr addrspace(1) %ptr.lane, ptr addrspace(1) inttoptr (i64 30
  ; CHECK: [[BASE1:%[^ ]+]] = select i1 %c, ptr addrspace(1) %ptr.lane1, ptr addrspace(1) null, !is_base_value
  ; CHECK: [[VAL1:%[^ ]+]] = select i1 %c, ptr addrspace(1) %ptr.lane1, ptr addrspace(1) inttoptr (i64 60
  ; CHECK: gc.statepoint
  call void @foo() [ "deopt"() ]
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}([[BASE0]], [[BASE0]])
  ; CHECK-DAG: call {{.*}}gc.relocate{{.*}}([[BASE1]], [[BASE1]])
  ; CHECK-DAG: [[R0:%[^ ]+]] = call {{.*}}gc.relocate{{.*}}([[BASE0]], [[VAL0]])
  ; CHECK-DAG: [[R1:%[^ ]+]] = call {{.*}}gc.relocate{{.*}}([[BASE1]], [[VAL1]])
  ; CHECK: store ptr addrspace(1) [[R0]], ptr %out
  ; CHECK: store ptr addrspace(1) [[R1]],
  store <2 x ptr addrspace(1)> %val, ptr %out
  ret void
}

!llvm.dbg.cu = !{!0}
!llvm.module.flags = !{!2}
!0 = distinct !DICompileUnit(language: DW_LANG_C, file: !1, emissionKind: FullDebug)
!1 = !DIFile(filename: "constants.cj", directory: "/")
!2 = !{i32 2, !"Debug Info Version", i32 3}
!3 = !DISubroutineType(types: !{})
!4 = distinct !DISubprogram(name: "test8", scope: !1, file: !1, line: 1, type: !3, unit: !0, spFlags: DISPFlagDefinition)
!5 = !DILocalVariable(name: "is_null", scope: !4, file: !1, line: 2)
!6 = !DILocation(line: 2, scope: !4)
