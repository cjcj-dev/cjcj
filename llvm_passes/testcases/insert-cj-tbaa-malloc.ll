; RUN: opt -passes='function(insert-cj-tbaa),verify' -S %s | FileCheck %s

%TypeInfo = type { ptr, i8, i8, i16, i32 }
%Obj = type { i64, i32 }
%Array = type { ptr, i64, [0 x i64] }
@obj.ti = constant %TypeInfo { ptr null, i8 -128, i8 0, i16 2, i32 16 }, !RelatedType !0
@array.ti = constant %TypeInfo { ptr null, i8 -126, i8 0, i16 2, i32 16 }, !RelatedType !1
@unknown.ti = constant %TypeInfo { ptr null, i8 -128, i8 0, i16 0, i32 16 }, !RelatedType !2

declare ptr addrspace(1) @llvm.cj.malloc.object(ptr, i32)
declare ptr addrspace(1) @llvm.cj.malloc.array(ptr, i64, i64)

define void @direct() gc "cangjie" {
; CHECK-LABEL: @direct(
; CHECK: load i64, ptr addrspace(1) %obj, {{.*}}!tbaa ![[OBJ:[0-9]+]]
; CHECK: load ptr, ptr addrspace(1) %arr, {{.*}}!tbaa ![[ARR:[0-9]+]]
; CHECK: load i64, ptr addrspace(1) %offset
; CHECK-NOT: !tbaa
; CHECK: load i64, ptr addrspace(1) %other
; CHECK-NOT: !tbaa
; CHECK: ret void
  %obj = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @obj.ti, i32 24)
  %a = load i64, ptr addrspace(1) %obj
  %arr = call ptr addrspace(1) @llvm.cj.malloc.array(ptr @array.ti, i64 1, i64 8)
  %b = load ptr, ptr addrspace(1) %arr
  %offset = getelementptr i8, ptr addrspace(1) %obj, i64 8
  %d = load i64, ptr addrspace(1) %offset
  %other = call ptr addrspace(1) @llvm.cj.malloc.object(ptr @unknown.ti, i32 24)
  %c = load i64, ptr addrspace(1) %other
  ret void
}

; CHECK-DAG: ![[OBJ]] = !{!{{[0-9]+}}, !{{[0-9]+}}, i64 0}
; CHECK-DAG: ![[ARR]] = !{!{{[0-9]+}}, !{{[0-9]+}}, i64 0}
!0 = !{%Obj undef}
!1 = !{%Array undef}
!2 = !{i64 undef}
