target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"

@vtable = constant [1 x ptr] [ptr @impl], !type !0

define i32 @impl(ptr %self, i32 %x) noinline {
  %r = mul i32 %x, 7
  ret i32 %r
}

!0 = !{i64 0, !"shape"}
