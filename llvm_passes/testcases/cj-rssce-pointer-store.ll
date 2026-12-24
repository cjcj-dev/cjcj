; RUN: opt -passes=cj-rssce -S < %s | FileCheck %s

; Storing a pointer writes the address, not the bytes it points to. Only a store
; of a loaded value copies memory.

%P = type { ptr }

declare i64 @read_field(ptr captures(none)) nounwind willreturn memory(read)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)

; Source propagation: %tmp holds the address of %x, not a copy of %x.
; CHECK-LABEL: define i64 @source(
; CHECK: call i64 @read_field(ptr %tmp)
define i64 @source() gc "cangjie" {
  %x = alloca %P
  %tmp = alloca %P
  store ptr %x, ptr %tmp
  %r = call i64 @read_field(ptr %tmp)
  ret i64 %r
}

; Destination propagation: %c1 holds the bytes of %x and %c2 its address.
; CHECK-LABEL: define i64 @dest(
; CHECK: call i64 @read_field(ptr %c2)
define i64 @dest(ptr %x) gc "cangjie" {
  %c1 = alloca %P
  %c2 = alloca %P
  call void @llvm.memcpy.p0.p0.i64(ptr %c1, ptr %x, i64 8, i1 false)
  store ptr %x, ptr %c2
  %r = call i64 @read_field(ptr %c2)
  ret i64 %r
}

; A volatile load must not be treated as a copy that can be repeated.
; CHECK-LABEL: define i64 @volatile_load(
; CHECK: call i64 @read_field(ptr %c2)
define i64 @volatile_load(ptr %x) gc "cangjie" {
  %c1 = alloca %P
  %c2 = alloca %P
  call void @llvm.memcpy.p0.p0.i64(ptr %c1, ptr %x, i64 8, i1 false)
  %v = load volatile ptr, ptr %x
  store ptr %v, ptr %c2
  %r = call i64 @read_field(ptr %c2)
  ret i64 %r
}

; A stored load is still a copy.
; CHECK-LABEL: define i64 @loaded(
; CHECK: call i64 @read_field(ptr %c1)
define i64 @loaded(ptr %x) gc "cangjie" {
  %c1 = alloca %P
  %c2 = alloca %P
  call void @llvm.memcpy.p0.p0.i64(ptr %c1, ptr %x, i64 8, i1 false)
  %v = load ptr, ptr %x
  store ptr %v, ptr %c2
  %r = call i64 @read_field(ptr %c2)
  ret i64 %r
}
