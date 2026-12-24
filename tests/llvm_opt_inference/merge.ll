; Each pair of bodies differs only in the metadata. The GC lowering reads layouts
; from it, so only @same0 and @same1 may be merged. MergeFunctions ignores Cangjie
; bodies of at most 10 instructions, and it does compare metadata on loads, so the
; layouts here are on calls and address computations.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

%RefFirst = type { ptr addrspace(1), i64 }
%RefSecond = type { i64, ptr addrspace(1) }

declare i64 @callee(i64)
declare i64 @layoutCallee(ptr addrspace(1))

define i64 @agg0(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %value = call i64 @layoutCallee(ptr addrspace(1) %object), !AggType !0
  %product = mul i64 %value, 7919
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}
define i64 @agg1(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %value = call i64 @layoutCallee(ptr addrspace(1) %object), !AggType !1
  %product = mul i64 %value, 7919
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}
define i64 @obj0(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %field = getelementptr inbounds i8, ptr addrspace(1) %object, i64 24, !objType !0
  %value = load i64, ptr addrspace(1) %field, align 8
  %product = mul i64 %value, 7927
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}
define i64 @obj1(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %field = getelementptr inbounds i8, ptr addrspace(1) %object, i64 24, !objType !1
  %value = load i64, ptr addrspace(1) %field, align 8
  %product = mul i64 %value, 7927
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}
define i64 @same0(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %value = call i64 @layoutCallee(ptr addrspace(1) %object), !AggType !0
  %product = mul i64 %value, 7933
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}
define i64 @same1(ptr addrspace(1) %object, i64 %x) gc "cangjie" {
  %value = call i64 @layoutCallee(ptr addrspace(1) %object), !AggType !0
  %product = mul i64 %value, 7933
  %a = xor i64 %product, %x
  %b = lshr i64 %a, 7
  %c = mul i64 %b, %x
  %d = xor i64 %c, %a
  %e = lshr i64 %d, 9
  %f = mul i64 %e, %a
  %g = xor i64 %f, %d
  %h = lshr i64 %g, 11
  %sum = add i64 %h, %x
  ret i64 %sum
}

; None of these calls comes from MergeFunctions, so their markers must survive.
define i64 @forward(i64 %x) gc "cangjie" {
  %value = tail call i64 @wide(i64 %x)
  ret i64 %value
}
define i64 @forwardMust(i64 %x) gc "cangjie" {
  %value = musttail call i64 @wide(i64 %x)
  ret i64 %value
}
define i64 @selfRecursive(i64 %x) gc "cangjie" {
entry:
  %done = icmp slt i64 %x, 1
  br i1 %done, label %exit, label %next
next:
  %less = sub i64 %x, 1
  %value = tail call i64 @selfRecursive(i64 %less)
  ret i64 %value
exit:
  ret i64 0
}
define i64 @wide(i64 %x) noinline gc "cangjie" {
  %value = call i64 @callee(i64 %x)
  %product = mul i64 %value, 7937
  ret i64 %product
}

!0 = !{%RefFirst undef}
!1 = !{%RefSecond undef}
