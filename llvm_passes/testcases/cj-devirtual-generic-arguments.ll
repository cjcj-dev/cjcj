; RUN: opt -passes='cgscc(cj-devirtual-opt),verify' -S %s | FileCheck %s
; The extension key is shared by every instantiation of Box<T>. Even
; an exact interface TypeInfo cannot prove that the receiver arguments match.

%TypeInfo = type { ptr, i8, i8, i16, i32, ptr, i32, i8, i8, i16, ptr, ptr, ptr, ptr, ptr, ptr, ptr, ptr }
%TypeTemplate = type { ptr, i8, i8, i16, i16, ptr, ptr, ptr, ptr, ptr, i16 }
%ExtensionDef = type { i32, i8, i8, i16, ptr, ptr, ptr, ptr }

@Int64.ti = external global %TypeInfo
@String.ti = external global %TypeInfo
@ints = private constant [1 x ptr] [ptr @Int64.ti]
@strings = private constant [1 x ptr] [ptr @String.ti]
@Box.tt = internal global %TypeTemplate zeroinitializer
@I.tt = internal global %TypeTemplate zeroinitializer
@BoxInt.ti = internal global %TypeInfo { ptr null, i8 -128, i8 0, i16 1, i32 16, ptr null, i32 0, i8 8, i8 1, i16 0, ptr null, ptr @Box.tt, ptr @ints, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@BoxString.ti = internal global %TypeInfo { ptr null, i8 -128, i8 0, i16 1, i32 16, ptr null, i32 0, i8 8, i8 1, i16 0, ptr null, ptr @Box.tt, ptr @strings, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@IInt.ti = internal global %TypeInfo { ptr null, i8 -127, i8 0, i16 0, i32 8, ptr null, i32 0, i8 8, i8 1, i16 0, ptr null, ptr @I.tt, ptr @ints, ptr null, ptr null, ptr null, ptr null, ptr null } #0
@"Box<T>_ed_I<T>" = internal global %ExtensionDef { i32 1, i8 1, i8 0, i16 0, ptr @Box.tt, ptr @IInt.ti, ptr null, ptr null }

declare i1 @CJ_MCC_IsSubType(ptr, ptr)

; CHECK-LABEL: define i1 @mismatch(
; CHECK: call i1 @CJ_MCC_IsSubType
define i1 @mismatch() {
  %r = call i1 @CJ_MCC_IsSubType(ptr @BoxString.ti, ptr @IInt.ti)
  ret i1 %r
}

; CHECK-LABEL: define i1 @match(
; CHECK: ret i1 true
define i1 @match() {
  %r = call i1 @CJ_MCC_IsSubType(ptr @BoxInt.ti, ptr @IInt.ti)
  ret i1 %r
}

attributes #0 = { "CFileKlass" }
