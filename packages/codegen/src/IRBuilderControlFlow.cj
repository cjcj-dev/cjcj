package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

private let CREATE_OVERFLOW_EXCEPTION_FUNC_NAME: String = "rt$CreateOverflowException_msg"
private let CREATE_ARITHMETIC_EXCEPTION_FUNC_NAME: String = "rt$CreateArithmeticException_msg"
private let THROW_EXCEPTION_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "ThrowException"
private let THROW_EXCEPTION_INTRINSIC_NAME: String = "llvm.cj.throw.exception"
private let GET_EXCEPTION_WRAPPER_INTRINSIC_NAME: String = "llvm.cj.get.exception.wrapper"
private let POST_THROW_EXCEPTION_INTRINSIC_NAME: String = "llvm.cj.post.throw.exception"

private func GetTypeDefFromImplicitUsedFuncParam(cgModule: CGModule, funcName: String,
    paramIndex: Int64): ArenaTypeRef {
    let functionValue = cgModule.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcName).getOrThrow()
    let functionType = (functionValue as ArenaFunction).getOrThrow().GetFuncType().getOrThrow()
    let classBaseType = functionType.GetParamType(paramIndex).StripAllRefs()
    CJC_ASSERT(classBaseType.IsClass())
    return classBaseType
}

private func CreateImplicitUsedFuncCall(irBuilder: IRBuilder2, funcMangledName: String,
    args: ArrayList<LLVMValueRef>): LLVMValueRef {
    let implicitImportedFunc = irBuilder.GetCGModule().GetOrInsertCGFunction(
        irBuilder.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcMangledName).getOrThrow())
    return irBuilder.CreateCallOrInvoke(implicitImportedFunc.GetRawFunction(), args)
}

private func CreateExceptionAndThrow(irBuilder: IRBuilder2, _: String,
    exceptionInitFuncName: String): Unit {
    if (irBuilder.GetCGContext().GetCompileOptions().freestanding) {
        let _ = irBuilder.CreateIntrinsicCallNoInvoke(
            "llvm.trap", ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>())
        let _ = irBuilder.CreateUnreachable()
        return
    }
    let exceptionClassType = GetTypeDefFromImplicitUsedFuncParam(
        irBuilder.GetCGModule(), exceptionInitFuncName, 0)
    let exceptionValue = irBuilder.CallClassIntrinsicAlloc(exceptionClassType)
    let initializedException = CreateImplicitUsedFuncCall(irBuilder, exceptionInitFuncName,
        ArrayList<LLVMValueRef>([exceptionValue, irBuilder.CreateTypeInfo(exceptionClassType)]))
    irBuilder.CallExceptionIntrinsicThrow(initializedException)
}

extend IRBuilder2 {
    public func CreateBr(dest: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildBr(builder.raw, dest) }
    }

    public func CreateCondBr(cond: LLVMValueRef, trueBranch: LLVMBasicBlockRef, falseBranch: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCondBr(builder.raw, cond, trueBranch, falseBranch) }
    }

    public func AttachColdBranchWeights(branchInst: LLVMValueRef, trueIsCold: Bool): Unit {
        if (branchInst.isNull() || unsafe { LLVMSelfhostIsBranchInst(branchInst) == 0 ||
            LLVMGetNumSuccessors(branchInst) != 2 }) {
            return
        }
        let md = if (trueIsCold) {
            GetCGContext().GetColdTrueBranchWeightsMD()
        } else {
            GetCGContext().GetColdFalseBranchWeightsMD()
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), branchInst, "prof", md)
    }

    public func CreateSwitch(cond: LLVMValueRef, defaultDest: LLVMBasicBlockRef, caseCountHint: UInt32): LLVMValueRef {
        return unsafe { LLVMBuildSwitch(builder.raw, cond, defaultDest, caseCountHint) }
    }

    public func AddSwitchCase(switchValue: LLVMValueRef, caseValue: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
        unsafe { LLVMAddCase(switchValue, caseValue, dest) }
    }

    public func CreateRetVoid(): LLVMValueRef {
        return unsafe { LLVMBuildRetVoid(builder.raw) }
    }

    public func CreateRet(value: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildRet(builder.raw, value) }
    }

    public func CreateEntryBasicBlock(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        return CreateEntryBasicBlockBeforeFirst(parent, name)
    }

    public func CreateBasicBlockAtEnd(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var result = LLVMNullBasicBlock()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMAppendBasicBlockInContext(GetLLVMContext().raw, parent, nameCString.value) }
        }
        return result
    }

    public func CreateEntryBasicBlockBeforeFirst(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var result = LLVMNullBasicBlock()
        try (nameCString = InstructionName(name)) {
            let oldEntry = unsafe { LLVMGetFirstBasicBlock(parent) }
            if (oldEntry.isNull()) {
                result = unsafe { LLVMAppendBasicBlockInContext(GetLLVMContext().raw, parent, nameCString.value) }
            } else {
                result = unsafe { LLVMInsertBasicBlockInContext(GetLLVMContext().raw, oldEntry, nameCString.value) }
            }
        }
        return result
    }

    public func CreateAndInsertBasicBlock(name: String): LLVMBasicBlockRef {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return LLVMNullBasicBlock()
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return LLVMNullBasicBlock()
        }
        let inserted = CreateEntryBasicBlock(currentFunction, name)
        unsafe { LLVMMoveBasicBlockAfter(inserted, currentBlock) }
        return inserted
    }

    internal func CreateAndInsertBasicBlockPair(firstName: String,
        secondName: String): (LLVMBasicBlockRef, LLVMBasicBlockRef) {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return (LLVMNullBasicBlock(), LLVMNullBasicBlock())
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return (LLVMNullBasicBlock(), LLVMNullBasicBlock())
        }
        let first = CreateEntryBasicBlock(currentFunction, firstName)
        unsafe { LLVMMoveBasicBlockAfter(first, currentBlock) }
        let second = CreateEntryBasicBlock(currentFunction, secondName)
        unsafe { LLVMMoveBasicBlockAfter(second, first) }
        return (first, second)
    }

    public func CreateAndInsertBasicBlocks(names: ArrayList<String>): ArrayList<LLVMBasicBlockRef> {
        let result = ArrayList<LLVMBasicBlockRef>()
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return result
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return result
        }
        var insertAfter = currentBlock
        for (name in names) {
            let created = CreateEntryBasicBlock(currentFunction, name)
            unsafe { LLVMMoveBasicBlockAfter(created, insertAfter) }
            result.add(created)
            insertAfter = created
        }
        return result
    }

    public func CreatePHI(valueType: LLVMTypeRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildPhi(builder.raw, valueType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildPhi(builder.raw, valueType, nameCString.value) }
        }
        return result
    }

    public func AddIncoming(phi: LLVMValueRef, values: ArrayList<LLVMValueRef>,
        blocks: ArrayList<LLVMBasicBlockRef>): Unit {
        if (values.size != blocks.size) {
            throw IllegalArgumentException("PHI incoming values and blocks must have the same length")
        }
        if (values.isEmpty()) {
            return
        }
        let valuePtr = operands.Copy(values)
        let blockPtr = incomingBlocks.Copy(blocks)
        unsafe { LLVMAddIncoming(phi, valuePtr, blockPtr, UInt32(values.size)) }
        // baseprop: CreatePHI has no operands yet; propagate when incomings land.
        // C++ IRBuilder.h:183-191 only BitCast; PHI join is selfhost guard.
        PropagateBasePtrFromOperands(phi, values)
    }

    public func CreateSelect(cond: LLVMValueRef, trueValue: LLVMValueRef, falseValue: LLVMValueRef,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildSelect(builder.raw, cond, trueValue, falseValue, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildSelect(builder.raw, cond, trueValue, falseValue, nameCString.value) }
            }
        }
        // baseprop: same invariant as BitCast (IRBuilder.h:183-191) for multi-arm join.
        PropagateBasePtrFromOperands(result, ArrayList<LLVMValueRef>([trueValue, falseValue]))
        return result
    }

    public func CreateUnreachable(): LLVMValueRef {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return LLVMNullValue()
        }
        if (!unsafe { LLVMGetBasicBlockTerminator(currentBlock) }.isNull()) {
            return LLVMNullValue()
        }
        return unsafe { LLVMBuildUnreachable(builder.raw) }
    }

    public func GetLandingPadType(): LLVMTypeRef {
        return unsafe { LLVMTokenTypeInContext(GetLLVMContext().raw) }
    }

    public func CreateLandingPad(landingPadType: LLVMTypeRef, numClauses: UInt32,
        name!: String = "landingpad"): LLVMValueRef {
        // A retained import can have a declaration cached before its body is emitted.
        let function = GetInsertFunction()
        if (!function.isNull() && !cgMod.HasPersonalityFunction(function)) {
            cgMod.SetExceptionIntrinsicPersonality(function)
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildLandingPad(builder.raw, landingPadType, LLVMNullValue(), numClauses, nameCString.value)
            }
        }
        return result
    }

    public func CreateLandingPad(numClauses: UInt32, name!: String = "landingpad"): LLVMValueRef {
        return CreateLandingPad(GetLandingPadType(), numClauses, name: name)
    }

    public func AddLandingPadClause(landingPad: LLVMValueRef, clause: LLVMValueRef): Unit {
        if (!landingPad.isNull() && !clause.isNull()) {
            unsafe { LLVMAddClause(landingPad, clause) }
        }
    }

    public func AddLandingPadCatchAllClause(landingPad: LLVMValueRef): Unit {
        let catchAll = unsafe {
            LLVMConstNull(LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32))
        }
        AddLandingPadClause(landingPad, catchAll)
    }

    public func GetLandingPadClauseCount(landingPad: LLVMValueRef): UInt32 {
        if (landingPad.isNull()) {
            return 0u32
        }
        return unsafe { LLVMGetNumClauses(landingPad) }
    }

    public func GetLandingPadClause(landingPad: LLVMValueRef, index: UInt32): LLVMValueRef {
        if (landingPad.isNull() || index >= GetLandingPadClauseCount(landingPad)) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetClause(landingPad, index) }
    }

    public func SetLandingPadCleanup(landingPad: LLVMValueRef, cleanup: Bool): Unit {
        if (!landingPad.isNull()) {
            unsafe { LLVMSetCleanup(landingPad, if (cleanup) { 1 } else { 0 }) }
        }
    }

    public func IsLandingPadCleanup(landingPad: LLVMValueRef): Bool {
        return !landingPad.isNull() && unsafe { LLVMIsCleanup(landingPad) } != 0
    }

    public func CreateResume(exceptionValue: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildResume(builder.raw, exceptionValue) }
    }

    public func CreateCleanupRet(catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCleanupRet(builder.raw, catchPad, block) }
    }

    public func CreateCatchRet(catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCatchRet(builder.raw, catchPad, block) }
    }

    public func CreateCatchPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = "catchpad"): LLVMValueRef {
        return CreateFuncletPad(parentPad, args, true, name: name)
    }

    public func CreateCleanupPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = "cleanuppad"): LLVMValueRef {
        return CreateFuncletPad(parentPad, args, false, name: name)
    }

    private func CreateFuncletPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>, isCatch: Bool,
        name!: String): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            let count = UInt32(args.size)
            result = if (isCatch) {
                unsafe { LLVMBuildCatchPad(builder.raw, parentPad, argsPtr, count, nameCString.value) }
            } else {
                unsafe { LLVMBuildCleanupPad(builder.raw, parentPad, argsPtr, count, nameCString.value) }
            }
        }
        return result
    }

    public func CreateCatchSwitch(parentPad: LLVMValueRef, unwindBlock: LLVMBasicBlockRef, handlerCountHint: UInt32,
        name!: String = "catchswitch"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildCatchSwitch(builder.raw, parentPad, unwindBlock, handlerCountHint, nameCString.value) }
        }
        return result
    }

    public func AddCatchSwitchHandler(catchSwitch: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
        if (!catchSwitch.isNull() && !dest.isNull()) {
            unsafe { LLVMAddHandler(catchSwitch, dest) }
        }
    }

    public func CreateOverflowOrArithmeticException(ident: String, isOverflow!: Bool = true): Unit {
        if (GetCGContext().GetCompileOptions().freestanding) {
            let _ = CreateIntrinsicCallNoInvoke("llvm.trap", ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>())
            let _ = CreateUnreachable()
            return
        }
        let helperName = if (isOverflow) { CREATE_OVERFLOW_EXCEPTION_FUNC_NAME } else {
            CREATE_ARITHMETIC_EXCEPTION_FUNC_NAME
        }
        if (isOverflow) {
            CheckNoHeapAlloc(helperName)
        }
        if (let Some((function, functionType)) <- cgMod.GetCachedExceptionHelper(isOverflow, ident)) {
            let _ = CreateCallOrInvoke0(function, functionType)
            let _ = CreateUnreachable()
            return
        }
        var cache = LLVMNullValue()
        // Without an insertion point this only declares the ordinary module
        // literal cache. Materializing its String here would create a GC root
        // in the caller's entry, even when the check never fails.
        try (declarations = IRBuilder2(cgMod)) {
            cache = declarations.CreateStringLiteral(ident)
        }
        // Use the collision-resolved global name, not just the literal hash.
        let cacheName = LLVMCStringToString(unsafe { LLVMGetValueName(cache) }).getOrThrow()
        let functionType = unsafe { LLVMFunctionType(LLVMVoidTypeInContext(GetLLVMContext().raw),
            CPointer<LLVMTypeRef>(), 0u32, 0) }
        let function = cgMod.GetOrInsertFunction(helperName + ".cold." + cacheName, functionType)
        if (unsafe { LLVMCountBasicBlocks(function) } == 0u32) {
            AddLinkageTypeMetadata(function, LLVMLinkage.Internal, false)
            SetCangjieGC(function)
            cgMod.SetExceptionIntrinsicPersonality(function)
            AddFnAttr(function, "noinline")
            AddFnAttr(function, "noreturn")
            AddFnAttr(function, "cold")
            AddFnAttr(function, "optsize")
            AddFnAttr(function, "minsize")
            try (body = IRBuilder2(cgMod),
                unwindScope = CodeGenUnwindBlockScope(cgMod, LLVMNullBasicBlock())) {
                body.SetInsertPoint(body.CreateEntryBasicBlock(function, "entry"))
                // Preserve the global read barrier and normal entry alloca
                // initialization/registration in the function owning the root.
                // No caller value or inferred storage lifetime crosses this call.
                let literal = body.ReadStringLiteralCache(cache, ident.size)
                let (constructor, _) = body.GetOrInsertRuntimeExceptionHelper(helperName)
                let exceptionValue = body.CreateCallOrInvoke(constructor,
                    ArrayList<LLVMValueRef>([literal]), name: "exception")
                body.CallExceptionIntrinsicThrow(exceptionValue)
            }
            // Generated functions do not pass through CGFunction.Opt. Finish
            // their aggregate initialization through the same producer used by
            // ordinary functions, including the required cj.memset intrinsic.
            // CreateEntryAlloca's entry null store remains in place as well.
            CGFunction.AddZeroInitForStructWithRefField(cgMod, function)
        }
        cgMod.CacheExceptionHelper(isOverflow, ident, (function, functionType))
        // The helper may unwind both while constructing and while throwing.
        // Its body must not inherit this function's landing pad; this call must.
        let _ = CreateCallOrInvoke0(function, functionType)
        let _ = CreateUnreachable()
    }

    public func CallExceptionIntrinsicThrow(exceptionValue: LLVMValueRef): Unit {
        if (GetCGContext().GetCompileOptions().freestanding) {
            let _ = CreateIntrinsicCallNoInvoke("llvm.trap", ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>())
            let _ = CreateUnreachable()
            return
        }
        let throwArgs = ArrayList<LLVMValueRef>()
        throwArgs.add(exceptionValue)
        let intrinsicCall = CreateIntrinsicCall(THROW_EXCEPTION_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), throwArgs)
        if (!intrinsicCall.isNull()) {
            AddFnAttr(intrinsicCall, "cold")
        } else {
            let throwType = GetThrowExceptionFunctionType()
            let throwFunction = GetOrInsertRuntimeFunction(THROW_EXCEPTION_FUNC_NAME, throwType)
            AddFnAttr(throwFunction, "cold")
            AddFnAttr(throwFunction, "noreturn")
            let call = CreateCallOrInvoke(throwFunction, throwArgs)
            AddFnAttr(call, "cold")
        }
        let _ = CreateUnreachable()
    }

    public func CallExceptionIntrinsicGetExceptionValue(): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        let exceptionValue = CreateIntrinsicCall(GET_EXCEPTION_WRAPPER_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args,
            name: "exception.wrapper")
        if (!exceptionValue.isNull()) {
            return exceptionValue
        }
        let fallbackType = MakeFunctionType(unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            ArrayList<LLVMTypeRef>())
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetExceptionWrapper", fallbackType), args,
            name: "exception.wrapper")
    }

    public func CallPostThrowExceptionIntrinsic(exceptionValue: LLVMValueRef): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(exceptionValue)
        let postThrowValue = CreateIntrinsicCall(POST_THROW_EXCEPTION_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args,
            name: "post.throw")
        if (!postThrowValue.isNull()) {
            return postThrowValue
        }
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) })
        let fallbackType = MakeFunctionType(ArenaCGType.GetRefType(GetLLVMContext()), paramTypes)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_PostThrowException", fallbackType), args,
            name: "post.throw")
    }

    public func CreateSpawnException(): Unit {
        let spawnExceptionClassName = "_CNat14SpawnExceptionE"
        let spawnExceptionInitFuncName = "_CNat14SpawnException6<init>Hv"
        CreateExceptionAndThrow(this, spawnExceptionClassName, spawnExceptionInitFuncName)
    }

    public func CreateHandleExceptionCall(exceptionValue: LLVMValueRef): LLVMValueRef {
        let helperName = "_CNat15handleExceptionHCNat9ExceptionE"
        if (let Some(helperValue) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            if (let Some(helperNode) <- (helperValue as ArenaFunction)) {
                let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
                if (let Some(funcTy) <- helperNode.GetFuncType()) {
                    let args = ArrayList<LLVMValueRef>()
                    args.add(CreateEntryAlloca(ArenaCGType.GetUnitType(GetLLVMContext())))
                    args.add(FixFuncArg(CGValue(exceptionValue, cgMod.GetArenaCGType(funcTy.GetParamType(0))),
                        helperFunc.signature.GetParamType(cgMod, 0)))
                    return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
                }
            }
        }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateEntryAlloca(ArenaCGType.GetUnitType(GetLLVMContext())))
        args.add(exceptionValue)
        return CreateImplicitUsedFunctionCall(helperName, args)
    }

    // Internal std.core declaration imported through IMPLICIT_USED. In
    // particular do not synthesize an external declaration for an old CJO.
    // CHIRType translates an Any interface parameter as exactly Ref<Any>.
    // A raw class value or a reference-to-reference is a different ABI.
    public static func IsResetFailureValueType(ty: ArenaTypeRef): Bool {
        if (let Some(reference) <- (ty.AsRefType())) {
            return reference.GetBaseType().IsAny()
        }
        return false
    }

    public func CreateResetFailureReportCall(exceptionRoot: LLVMValueRef, context: LLVMValueRef,
        notify: LLVMValueRef): LLVMValueRef {
        var helper: Option<ArenaFunction> = None
        for (fn in GetCGContext().GetCGPkgContext().GetDeclarations().GetGlobalFunctions()) {
            if (fn.GetPackageName() == "std.core" && fn.GetSrcCodeIdentifier() == "reportResetFailureV1") {
                if (helper.isSome()) {
                    throw IllegalStateException("ambiguous std.core reportResetFailureV1 declaration")
                }
                helper = Some(fn)
            }
        }
        let fn = helper ?? throw IllegalStateException("std.core lacks reportResetFailureV1; rebuild the paired standard library")
        let funcTy = fn.GetFuncType().getOrThrow()
        let cgFunc = cgMod.GetOrInsertCGFunction(fn)
        let cgFuncTy = cgFunc.signature
        let retTy = cgMod.GetArenaCGType(funcTy.GetReturnType()).GetLLVMType()
        if (funcTy.GetParamTypes().size != 4 || !IsResetFailureValueType(funcTy.GetParamType(0)) || cgFuncTy.HasSRet() ||
            funcTy.GetReturnType().GetTypeKind() != TypeKind.TYPE_INT32 ||
            unsafe { LLVMGetTypeKind(retTy) } != BUILDER_LLVM_INTEGER_TYPE_KIND ||
            unsafe { LLVMGetIntTypeWidth(retTy) } != 32u32 ||
            unsafe { LLVMCountParams(cgFunc.GetRawFunction()) } != 4u32) {
            throw IllegalStateException("incompatible std.core reportResetFailureV1 declaration")
        }
        for (i in 1..4) {
            let nativePointer = (funcTy.GetParamType(i).AsCPointerType()) ??
                throw IllegalStateException("reportResetFailureV1 requires native pointer parameters")
            let element = nativePointer.GetElementType()
            if ((i == 1 && element.GetTypeKind() != TypeKind.TYPE_UINT8) || (i > 1 && !element.IsUnit())) {
                throw IllegalStateException("incompatible reportResetFailureV1 pointer parameter")
            }
        }
        let ptrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        // These are the existing target-runtime services. Only metadata and
        // native UTF-8 storage cross the later notification, never this ref.
        let typeArgs = ArrayList<LLVMValueRef>([
            RuntimeObjectArgument("CJ_MCC_GetTypeForAny", CreateLoad(refTy, exceptionRoot))
        ])
        let typeForAnyTy = MakeFunctionTypeFromArgs(ptrTy, typeArgs)
        let typeInfo = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetTypeForAny", typeForAnyTy), typeArgs)
        let typeNameTy = MakeFunctionType(ptrTy, ArrayList<LLVMTypeRef>([ptrTy]))
        let typeName = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetTypeName", typeNameTy),
            ArrayList<LLVMValueRef>([typeInfo]))
        let values = ArrayList<LLVMValueRef>([CreateLoad(refTy, exceptionRoot), typeName, context, notify])
        let args = ArrayList<LLVMValueRef>()
        for (i in 0..4) {
            args.add(FixFuncArg(CGValue(values[i], cgMod.GetArenaCGType(funcTy.GetParamType(i))),
                cgFuncTy.GetParamType(cgMod, i)))
        }
        return CreateCallOrInvoke(cgFunc.GetRawFunction(), args)
    }

    public func CreateEPrintlnCall(message: String): LLVMValueRef {
        let helperName = "_CNat8eprintlnHRNat6StringE"
        if (let Some(helperValue) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            if (let Some(helperNode) <- (helperValue as ArenaFunction)) {
                let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
                if (let Some(funcTy) <- helperNode.GetFuncType()) {
                    let paramRefTy = GetCGContext().declarations.GetRefTy(funcTy.GetParamType(0))
                    let args = ArrayList<LLVMValueRef>()
                    args.add(CreateEntryAlloca(ArenaCGType.GetUnitType(GetLLVMContext())))
                    args.add(FixFuncArg(CGValue(CreateStringLiteral(message), cgMod.GetArenaCGType(paramRefTy)),
                        helperFunc.signature.GetParamType(cgMod, 0)))
                    return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
                }
            }
        }
        return LLVMNullValue()
    }

    public func CreateNegativeArraySizeException(): Unit {
        let negativeArraySizeExceptionClassName = "_CNat26NegativeArraySizeExceptionE"
        let negativeArraySizeExceptionInitFuncName = "_CNat26NegativeArraySizeException6<init>Hv"
        CreateExceptionAndThrow(this, negativeArraySizeExceptionClassName, negativeArraySizeExceptionInitFuncName)
    }

    public func CreateOutOfBoundException(): Unit {
        let indexOutOfBoundsExceptionClassName = "_CNat25IndexOutOfBoundsExceptionE"
        let indexOutOfBoundsExceptionInitFuncName = "_CNat25IndexOutOfBoundsException6<init>Hv"
        CreateExceptionAndThrow(this, indexOutOfBoundsExceptionClassName, indexOutOfBoundsExceptionInitFuncName)
    }

    public func CreateRunTimeInvalidGenericParamException(): Unit {
        let invalidGenericParamExceptionClassName = "_CNat9ExceptionE"
        let invalidGenericParamExceptionInitFuncName = "_CNat9Exception6<init>Hv"
        CreateExceptionAndThrow(this, invalidGenericParamExceptionClassName, invalidGenericParamExceptionInitFuncName)
    }

    private func GetOrInsertRuntimeExceptionHelper(funcName: String): (LLVMValueRef, LLVMTypeRef) {
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcName)) {
            let cgFunctionValue = cgMod.GetOrInsertCGFunction(helperNode)
            let rawFn = cgFunctionValue.GetRawFunction()
            AddFnAttr(rawFn, "cj.exception.factory")
            return (rawFn, cgFunctionValue.signature.LLVMType())
        }
        let fallbackType = GetRuntimeExceptionHelperType()
        let rawFn = GetOrInsertRuntimeFunction(funcName, fallbackType)
        AddFnAttr(rawFn, "cj.exception.factory")
        AddParamAttr(rawFn, 0u32, "readonly")
        AddCapturesNoneAttribute(rawFn, 0u32)
        return (rawFn, fallbackType)
    }

    internal func CreateImplicitUsedFunctionCall(helperName: String, args: ArrayList<LLVMValueRef>): LLVMValueRef {
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
            return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
        }
        let helperType = MakeFunctionTypeFromArgs(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, args)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(helperName, helperType), args)
    }

    private func GetRuntimeExceptionHelperType(): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(GetCjStringRefType())
        return MakeFunctionType(ArenaCGType.GetRefType(GetLLVMContext()), paramTypes)
    }

    private func GetThrowExceptionFunctionType(): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(ArenaCGType.GetRefType(GetLLVMContext()))
        return MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, paramTypes)
    }

    private func GetCjStringRefType(): LLVMTypeRef {
        // `String` is a fully-sized struct, so a String* parameter lives in address space 0, not 1
        return unsafe { LLVMPointerType(GetCGContext().GetCjStringType(), 0u32) }
    }
}
