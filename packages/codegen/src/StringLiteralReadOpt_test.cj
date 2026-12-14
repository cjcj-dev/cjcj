package cjcj::codegen

import std.unittest.*
import std.unittest.testmacro.*

private func CountSubstr(haystack: String, needle: String): Int64 {
    if (needle.isEmpty()) { return 0 }
    return haystack.split(needle).size - 1
}

private func BuildStringLiteralStructType(ctx: LLVMContextHandle): LLVMTypeRef {
    let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
    let refTy = unsafe { LLVMPointerType(i8Ty, 1u32) }
    let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
    var st = LLVMNullType()
    try (name = unsafe { LibC.mallocCString("record.std.core:String") }.asResource()) {
        st = unsafe { LLVMStructCreateNamed(ctx.raw, name.value) }
    }
    try (fields = LibC.malloc<LLVMTypeRef>(count: 3).asResource()) {
        unsafe {
            (fields.value + 0).write(refTy)
            (fields.value + 1).write(i32Ty)
            (fields.value + 2).write(i32Ty)
            LLVMSelfhostSetStructBodyForCJ(st, fields.value, 3u32, 0)
        }
    }
    return st
}

private func EmitLiteralInit(
    ctx: LLVMContextHandle,
    builder: LLVMBuilderHandle,
    strTy: LLVMTypeRef,
    backingGV: LLVMValueRef,
    constStrGV: LLVMValueRef,
    byteCount: Int64,
    readStaticRefFn: LLVMValueRef,
    readStaticRefTy: LLVMTypeRef,
    slot: LLVMValueRef
): Unit {
    let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
    var backingVal = LLVMNullValue()
    try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
        unsafe {
            args.value.write(backingGV)
            backingVal = LLVMBuildCall2(builder.raw, readStaticRefTy, readStaticRefFn, args.value, 1u32, EMPTY_CSTRING)
        }
    }
    let f0 = unsafe { LLVMBuildStructGEP2(builder.raw, strTy, slot, 0u32, EMPTY_CSTRING) }
    unsafe { let _ = LLVMBuildStore(builder.raw, backingVal, f0) }
    let srcOffsetPtr = unsafe { LLVMBuildStructGEP2(builder.raw, strTy, constStrGV, 1u32, EMPTY_CSTRING) }
    let startVal = unsafe { LLVMBuildLoad2(builder.raw, i32Ty, srcOffsetPtr, EMPTY_CSTRING) }
    let f1 = unsafe { LLVMBuildStructGEP2(builder.raw, strTy, slot, 1u32, EMPTY_CSTRING) }
    unsafe { let _ = LLVMBuildStore(builder.raw, startVal, f1) }
    let f2 = unsafe { LLVMBuildStructGEP2(builder.raw, strTy, slot, 2u32, EMPTY_CSTRING) }
    let lenVal = unsafe { LLVMConstInt(i32Ty, UInt64(byteCount), 0) }
    unsafe { let _ = LLVMBuildStore(builder.raw, lenVal, f2) }
}

@Test
public class StringLiteralReadOptTest {
    @TestCase
    public func csesDominatedBackingReadsAndIdenticalLiteralAllocasAcrossBlocks(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("string_lit_opt_test", ctx)) {
                let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let ptrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
                let refTy = unsafe { LLVMPointerType(i8Ty, 1u32) }
                let strTy = BuildStringLiteralStructType(ctx)
                let strPtrTy = unsafe { LLVMPointerType(strTy, 0u32) }

                var backingGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString(".cjstring.backing") }.asResource()) {
                    backingGV = unsafe { LLVMAddGlobal(mod.raw, refTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(backingGV, LLVMConstNull(refTy))
                        LLVMSetLinkage(backingGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }
                var constEmptyGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("$const_cjstring.empty") }.asResource()) {
                    constEmptyGV = unsafe { LLVMAddGlobal(mod.raw, strTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(constEmptyGV, LLVMConstNull(strTy))
                        LLVMSetGlobalConstant(constEmptyGV, 1)
                        LLVMSetLinkage(constEmptyGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }

                var readStaticRefTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(ptrTy)
                        readStaticRefTy = LLVMFunctionType(refTy, params.value, 1u32, 0)
                    }
                }
                var readStaticRefFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("llvm.cj.gcread.static.ref") }.asResource()) {
                    readStaticRefFn = unsafe { LLVMAddFunction(mod.raw, n.value, readStaticRefTy) }
                }

                var consumeTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(strPtrTy)
                        consumeTy = LLVMFunctionType(voidTy, params.value, 1u32, 0)
                    }
                }
                var consumeFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default7consumeHRNat6StringE") }.asResource()) {
                    consumeFn = unsafe { LLVMAddFunction(mod.raw, n.value, consumeTy) }
                }

                let fnTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                var testFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default6callerHv") }.asResource()) {
                    testFn = unsafe { LLVMAddFunction(mod.raw, n.value, fnTy) }
                }
                var entryBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                var nextBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                try (n = unsafe { LibC.mallocCString("entry") }.asResource()) {
                    entryBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, testFn, n.value) }
                }
                try (n = unsafe { LibC.mallocCString("next") }.asResource()) {
                    nextBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, testFn, n.value) }
                }

                try (builder = LLVMBuilderHandle.Create(ctx)) {
                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, entryBB) }
                    var s1 = LLVMNullValue()
                    var s2 = LLVMNullValue()
                    try (n1 = unsafe { LibC.mallocCString("string.literal.1") }.asResource(),
                         n2 = unsafe { LibC.mallocCString("string.literal.2") }.asResource()) {
                        s1 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n1.value) }
                        s2 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n2.value) }
                    }
                    let backingPtr = unsafe { LLVMBuildBitCast(builder.raw, backingGV, ptrTy, EMPTY_CSTRING) }
                    EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s1)
                    try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                        unsafe {
                            args.value.write(s1)
                            let _ = LLVMBuildCall2(builder.raw, consumeTy, consumeFn, args.value, 1u32, EMPTY_CSTRING)
                        }
                    }
                    unsafe { let _ = LLVMBuildBr(builder.raw, nextBB) }

                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, nextBB) }
                    EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s2)
                    try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                        unsafe {
                            args.value.write(s2)
                            let _ = LLVMBuildCall2(builder.raw, consumeTy, consumeFn, args.value, 1u32, EMPTY_CSTRING)
                        }
                    }
                    unsafe { let _ = LLVMBuildRetVoid(builder.raw) }
                }

                let beforeIR = LLVMCStringToString(unsafe { LLVMPrintValueToString(testFn) }) ?? ""
                @Expect(CountSubstr(beforeIR, "@llvm.cj.gcread.static.ref("), 2)
                @Expect(CountSubstr(beforeIR, "alloca %\"record.std.core:String\""), 2)

                unsafe {
                    LLVMSelfhostBeginFrontendLoops()
                    LLVMSelfhostOptimizeFrontendLoops(mod.raw)
                    LLVMSelfhostEndFrontendLoops()
                }

                let afterIR = LLVMCStringToString(unsafe { LLVMPrintValueToString(testFn) }) ?? ""
                @Expect(CountSubstr(afterIR, "@llvm.cj.gcread.static.ref("), 1)
                @Expect(CountSubstr(afterIR, "alloca %\"record.std.core:String\""), 1)
                @Expect(CountSubstr(afterIR, "@_CN7default7consumeHRNat6StringE("), 2)
            }
        }
    }

    @TestCase
    public func preservesNonDominatingSiblingBranchesAndPackageInit(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("string_lit_opt_sibling_test", ctx)) {
                let i1Ty = unsafe { LLVMInt1TypeInContext(ctx.raw) }
                let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let ptrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
                let refTy = unsafe { LLVMPointerType(i8Ty, 1u32) }
                let strTy = BuildStringLiteralStructType(ctx)
                let strPtrTy = unsafe { LLVMPointerType(strTy, 0u32) }

                var backingGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString(".cjstring.backing") }.asResource()) {
                    backingGV = unsafe { LLVMAddGlobal(mod.raw, refTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(backingGV, LLVMConstNull(refTy))
                        LLVMSetLinkage(backingGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }
                var constEmptyGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("$const_cjstring.empty") }.asResource()) {
                    constEmptyGV = unsafe { LLVMAddGlobal(mod.raw, strTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(constEmptyGV, LLVMConstNull(strTy))
                        LLVMSetGlobalConstant(constEmptyGV, 1)
                        LLVMSetLinkage(constEmptyGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }

                var readStaticRefTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(ptrTy)
                        readStaticRefTy = LLVMFunctionType(refTy, params.value, 1u32, 0)
                    }
                }
                var readStaticRefFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("llvm.cj.gcread.static.ref") }.asResource()) {
                    readStaticRefFn = unsafe { LLVMAddFunction(mod.raw, n.value, readStaticRefTy) }
                }

                var consumeTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(strPtrTy)
                        consumeTy = LLVMFunctionType(voidTy, params.value, 1u32, 0)
                    }
                }
                var consumeFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default7consumeHRNat6StringE") }.asResource()) {
                    consumeFn = unsafe { LLVMAddFunction(mod.raw, n.value, consumeTy) }
                }

                // Function with two non-dominating sibling branches.
                var branchFnTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(i1Ty)
                        branchFnTy = LLVMFunctionType(voidTy, params.value, 1u32, 0)
                    }
                }
                var branchFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default6branchHb") }.asResource()) {
                    branchFn = unsafe { LLVMAddFunction(mod.raw, n.value, branchFnTy) }
                }
                var entryBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                var thenBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                var elseBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                try (n = unsafe { LibC.mallocCString("entry") }.asResource()) {
                    entryBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, branchFn, n.value) }
                }
                try (n = unsafe { LibC.mallocCString("then") }.asResource()) {
                    thenBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, branchFn, n.value) }
                }
                try (n = unsafe { LibC.mallocCString("else") }.asResource()) {
                    elseBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, branchFn, n.value) }
                }

                try (builder = LLVMBuilderHandle.Create(ctx)) {
                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, entryBB) }
                    var s1 = LLVMNullValue()
                    var s2 = LLVMNullValue()
                    try (n1 = unsafe { LibC.mallocCString("string.literal.1") }.asResource(),
                         n2 = unsafe { LibC.mallocCString("string.literal.2") }.asResource()) {
                        s1 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n1.value) }
                        s2 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n2.value) }
                    }
                    let backingPtr = unsafe { LLVMBuildBitCast(builder.raw, backingGV, ptrTy, EMPTY_CSTRING) }
                    let cond = unsafe { LLVMGetParam(branchFn, 0u32) }
                    unsafe { let _ = LLVMBuildCondBr(builder.raw, cond, thenBB, elseBB) }

                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, thenBB) }
                    EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s1)
                    try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                        unsafe {
                            args.value.write(s1)
                            let _ = LLVMBuildCall2(builder.raw, consumeTy, consumeFn, args.value, 1u32, EMPTY_CSTRING)
                        }
                    }
                    unsafe { let _ = LLVMBuildRetVoid(builder.raw) }

                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, elseBB) }
                    EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s2)
                    try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                        unsafe {
                            args.value.write(s2)
                            let _ = LLVMBuildCall2(builder.raw, consumeTy, consumeFn, args.value, 1u32, EMPTY_CSTRING)
                        }
                    }
                    unsafe { let _ = LLVMBuildRetVoid(builder.raw) }
                }

                unsafe {
                    LLVMSelfhostBeginFrontendLoops()
                    LLVMSelfhostOptimizeFrontendLoops(mod.raw)
                    LLVMSelfhostEndFrontendLoops()
                }

                let afterIR = LLVMCStringToString(unsafe { LLVMPrintValueToString(branchFn) }) ?? ""
                @Expect(CountSubstr(afterIR, "@llvm.cj.gcread.static.ref("), 2)
                @Expect(CountSubstr(afterIR, "alloca %\"record.std.core:String\""), 2)
            }
        }
    }

    @TestCase
    public func hoistsDominatingAllocaAndPreservesMaxAlignment(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("string_lit_opt_hoist_align_test", ctx)) {
                let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                let i32Ty = unsafe { LLVMInt32TypeInContext(ctx.raw) }
                let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
                let ptrTy = unsafe { LLVMPointerType(i8Ty, 0u32) }
                let refTy = unsafe { LLVMPointerType(i8Ty, 1u32) }
                let strTy = BuildStringLiteralStructType(ctx)
                let strPtrTy = unsafe { LLVMPointerType(strTy, 0u32) }

                var backingGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString(".cjstring.backing") }.asResource()) {
                    backingGV = unsafe { LLVMAddGlobal(mod.raw, refTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(backingGV, LLVMConstNull(refTy))
                        LLVMSetLinkage(backingGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }
                var constEmptyGV = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("$const_cjstring.empty") }.asResource()) {
                    constEmptyGV = unsafe { LLVMAddGlobal(mod.raw, strTy, n.value) }
                    unsafe {
                        LLVMSetInitializer(constEmptyGV, LLVMConstNull(strTy))
                        LLVMSetGlobalConstant(constEmptyGV, 1)
                        LLVMSetLinkage(constEmptyGV, LLVMLinkageValue(LLVMLinkage.Private))
                    }
                }

                var readStaticRefTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(ptrTy)
                        readStaticRefTy = LLVMFunctionType(refTy, params.value, 1u32, 0)
                    }
                }
                var readStaticRefFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("llvm.cj.gcread.static.ref") }.asResource()) {
                    readStaticRefFn = unsafe { LLVMAddFunction(mod.raw, n.value, readStaticRefTy) }
                }

                var consumeI32Ty = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(i32Ty)
                        consumeI32Ty = LLVMFunctionType(voidTy, params.value, 1u32, 0)
                    }
                }
                var consumeI32Fn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default10consumeLenHi") }.asResource()) {
                    consumeI32Fn = unsafe { LLVMAddFunction(mod.raw, n.value, consumeI32Ty) }
                }

                var consumeStrTy = LLVMNullType()
                try (params = LibC.malloc<LLVMTypeRef>(count: 1).asResource()) {
                    unsafe {
                        params.value.write(strPtrTy)
                        consumeStrTy = LLVMFunctionType(voidTy, params.value, 1u32, 0)
                    }
                }
                var consumeStrFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default7consumeHRNat6StringE") }.asResource()) {
                    consumeStrFn = unsafe { LLVMAddFunction(mod.raw, n.value, consumeStrTy) }
                }

                let fnTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
                var testFn = LLVMNullValue()
                try (n = unsafe { LibC.mallocCString("_CN7default10hoistAlignHv") }.asResource()) {
                    testFn = unsafe { LLVMAddFunction(mod.raw, n.value, fnTy) }
                }
                var entryBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                var nextBB = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
                try (n = unsafe { LibC.mallocCString("entry") }.asResource()) {
                    entryBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, testFn, n.value) }
                }
                try (n = unsafe { LibC.mallocCString("next") }.asResource()) {
                    nextBB = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, testFn, n.value) }
                }

                try (builder = LLVMBuilderHandle.Create(ctx)) {
                    unsafe { LLVMPositionBuilderAtEnd(builder.raw, entryBB) }
                    // Allocate s2 BEFORE s1 with stricter alignment, and take an entry-block
                    // struct GEP of s2 BEFORE s1 (non-noop even under opaque pointers), while
                    // initializing s1 first (so s1 dominates s2).
                    var s2 = LLVMNullValue()
                    var s1 = LLVMNullValue()
                    try (n2 = unsafe { LibC.mallocCString("string.literal.2") }.asResource(),
                         n1 = unsafe { LibC.mallocCString("string.literal.1") }.asResource()) {
                        s2 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n2.value) }
                        unsafe { LLVMSetAlignment(s2, 16u32) }
                        let s2LenPtr = unsafe { LLVMBuildStructGEP2(builder.raw, strTy, s2, 2u32, EMPTY_CSTRING) }
                        s1 = unsafe { LLVMBuildAlloca(builder.raw, strTy, n1.value) }
                        unsafe { LLVMSetAlignment(s1, 8u32) }

                        let backingPtr = unsafe { LLVMBuildBitCast(builder.raw, backingGV, ptrTy, EMPTY_CSTRING) }
                        EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s1)
                        try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                            unsafe {
                                args.value.write(s1)
                                let _ = LLVMBuildCall2(builder.raw, consumeStrTy, consumeStrFn, args.value, 1u32, EMPTY_CSTRING)
                            }
                        }
                        unsafe { let _ = LLVMBuildBr(builder.raw, nextBB) }

                        unsafe { LLVMPositionBuilderAtEnd(builder.raw, nextBB) }
                        EmitLiteralInit(ctx, builder, strTy, backingPtr, constEmptyGV, 0, readStaticRefFn, readStaticRefTy, s2)
                        let s2Len = unsafe { LLVMBuildLoad2(builder.raw, i32Ty, s2LenPtr, EMPTY_CSTRING) }
                        try (args = LibC.malloc<LLVMValueRef>(count: 1).asResource()) {
                            unsafe {
                                args.value.write(s2Len)
                                let _ = LLVMBuildCall2(builder.raw, consumeI32Ty, consumeI32Fn, args.value, 1u32, EMPTY_CSTRING)
                            }
                        }
                        unsafe { let _ = LLVMBuildRetVoid(builder.raw) }
                    }
                }

                @Expect(VerifyFunction(testFn), true)
                unsafe {
                    LLVMSelfhostBeginFrontendLoops()
                    LLVMSelfhostOptimizeFrontendLoops(mod.raw)
                    LLVMSelfhostEndFrontendLoops()
                }
                // Verifies SSA dominance (s1 was hoisted before s2Cast) and max alignment preserved.
                @Expect(VerifyFunction(testFn), true)
                let afterIR = LLVMCStringToString(unsafe { LLVMPrintValueToString(testFn) }) ?? ""
                @Expect(CountSubstr(afterIR, "@llvm.cj.gcread.static.ref("), 1)
                @Expect(CountSubstr(afterIR, "alloca %\"record.std.core:String\""), 1)
                @Expect(afterIR.contains("align 16"), true)
            }
        }
    }
}
