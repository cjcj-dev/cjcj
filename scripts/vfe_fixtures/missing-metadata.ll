; GlobalDCE only registers function tables belonging to annotated ExtensionDefs.
; The unknown first argument of Pair must not hide the last argument of Triple.
; RUN: opt -passes=globaldce --cangjie-pipeline --enable-cangjie-typeinfo-elimination=false -S %s | FileCheck %s
; CHECK: @annotated = global [2 x i8*] [i8* bitcast (i32 ()* @live to i8*), i8* null]
; CHECK: @unannotated = global [1 x i8*] [i8* bitcast (i32 ()* @keep to i8*)]
; CHECK: @other = global [1 x i8*] [i8* bitcast (i32 ()* @alsoLive to i8*)]
; CHECK: @different = global [1 x i8*] zeroinitializer
%ExtensionDef = type { i32, i8, i8, i16, i8*, i8*, i8*, i8* }
@I.tt = internal global i8 0
@Pair.tt = internal global i8 0
@Bool.ti = internal global i8 0
@Int64.ti = internal global i8 0
@target = internal global i8 0
@annotated = global [2 x i8*] [i8* bitcast (i32 ()* @live to i8*), i8* bitcast (i32 ()* @dead to i8*)]
@unannotated = global [1 x i8*] [i8* bitcast (i32 ()* @keep to i8*)]
@other = global [1 x i8*] [i8* bitcast (i32 ()* @alsoLive to i8*)]
@different = global [1 x i8*] [i8* bitcast (i32 ()* @mismatch to i8*)]
@first = global %ExtensionDef { i32 0, i8 1, i8 0, i16 0, i8* @target, i8* @I.tt, i8* null, i8* bitcast ([2 x i8*]* @annotated to i8*) }, !inheritedType !0 #0
@second = global %ExtensionDef { i32 0, i8 1, i8 0, i16 0, i8* @target, i8* @I.tt, i8* null, i8* bitcast ([1 x i8*]* @unannotated to i8*) } #0
@third = global %ExtensionDef { i32 0, i8 1, i8 0, i16 0, i8* @target, i8* @I.tt, i8* null, i8* bitcast ([1 x i8*]* @other to i8*) }, !inheritedType !1 #0
@fourth = global %ExtensionDef { i32 0, i8 1, i8 0, i16 0, i8* @target, i8* @I.tt, i8* null, i8* bitcast ([1 x i8*]* @different to i8*) }, !inheritedType !2 #0
attributes #0 = { "CFileMTable" }
!0 = !{!"I.tt", !3, !"Int64.ti", !"Bool.ti"}
!1 = !{!"I.tt", !4, !"Int64.ti", !"Bool.ti"}
!2 = !{!"I.tt", !3, !"Int64.ti", !"Int64.ti"}
!3 = !{!"Pair.tt", !"Int64.ti", !"Bool.ti"}
!4 = !{!"Pair.tt", !"Bool.ti", !"Bool.ti"}
!5 = !{!"I.tt", !6, !"Int64.ti", !"Bool.ti"}
!6 = !{!"Pair.tt", !7, !"Bool.ti"}
!7 = !{!"$g"}
declare i8* @llvm.cj.vfe.info(i8*, metadata, i64)
define i8* @lookup(i8* %p) {
  %v = call i8* @llvm.cj.vfe.info(i8* %p, metadata !5, i64 0)
  ret i8* %v
}
define internal i32 @live() { ret i32 17 }
define internal i32 @dead() { ret i32 0 }
define internal i32 @keep() { ret i32 25 }
define internal i32 @alsoLive() { ret i32 26 }
define internal i32 @mismatch() { ret i32 0 }
