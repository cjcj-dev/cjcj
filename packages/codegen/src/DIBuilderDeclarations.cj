package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT

// The first path component names the root, whose LLVM scope is the subprogram.
struct LexicalBlockKey <: Hashable & Equatable<LexicalBlockKey> {
    LexicalBlockKey(let root: Int64, let parent: UIntNative, let child: Int64) {}

    @OverflowWrapping
    public func hashCode(): Int64 {
        return (root * 31 + parent.hashCode()) * 31 + child
    }

    public operator func ==(other: LexicalBlockKey): Bool {
        return root == other.root && parent == other.parent && child == other.child
    }

    public operator func !=(other: LexicalBlockKey): Bool { return !(this == other) }
}

extend DIBuilder {
    public func EmitDeclare(debugNode: ArenaExpr, curBB: LLVMBasicBlockRef, pointerWrapper!: Bool = false): Unit {
        if (raw.isNull()) { return }
        CJC_ASSERT(cgMod.GetCGContext().GetCompileOptions().enableCompileDebug)
        let parent = unsafe { LLVMGetBasicBlockParent(curBB) }
        let subprogram = unsafe { LLVMGetSubprogram(parent) }
        if (subprogram.isNull()) {
            return
        }
        if (debugNode.Operand(0).IsParameter()) {
            CreateParameter(debugNode, curBB, pointerWrapper)
            return
        }
        let identifier = debugNode.DebugName()
        let position = debugNode.GetDebugLocation()
        let scope = GetOrCreateScope(position, subprogram)
        let diFile = GetOrCreateFile(position)
        let ty = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        let isReadOnly = debugNode.Operand(0).TestAttr(Attribute.READONLY)
        var diType = GetOrCreateType(ty, isReadOnly: isReadOnly)
        let expr = ArrayList<UInt64>()
        var flags = FlagZero
        let hasSize = cgMod.GetArenaCGType(ty).GetSize().isSome()
        if (IsReferenceType(ty, cgMod) || ty.IsGeneric() || !hasSize) {
            if (IsOptionOrOptionLike(ty) && hasSize) {
                if (!IsOption(ty)) {
                    diType = CreatePointerType(diType)
                }
            } else {
                flags |= FlagObjectPointer
                expr.add(DW_OP_deref)
            }
        } else if (pointerWrapper) {
            expr.add(DW_OP_deref)
        }
        let llvmValue = cgMod.GetMappedCGValue(debugNode.Operand(0)).GetRawValue()
        let begin = position.GetBeginPos()
        let localVariable = createAutoVariable(scope, identifier, diFile, begin.line, diType, true, flags, 0u32)
        let location = unsafe {
            LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, begin.line, begin.column, scope,
                LLVMNullMetadata())
        }
        insertDeclare(llvmValue, localVariable, createExpression(expr), location, curBB)
    }

    public func EmitUnBoxDeclare(exprNode: ArenaExpr, ty: ArenaTypeRef, name: String, value: LLVMValueRef,
        curBB: LLVMBasicBlockRef): Unit {
        if (raw.isNull()) { return }
        let position = exprNode.GetDebugLocation()
        let parent = unsafe { LLVMGetBasicBlockParent(curBB) }
        let scope = GetOrCreateScope(position, unsafe { LLVMGetSubprogram(parent) })
        let diFile = GetOrCreateFile(position)
        var diType = GetOrCreateType(ty)
        let flags = FlagObjectPointer
        let expr = ArrayList<UInt64>([DW_OP_deref])
        if (IsReferenceType(ty, cgMod)) {
            diType = CreatePointerType(diType)
            if (!ty.IsEnum()) {
                expr.add(DW_OP_deref)
            }
        }
        let begin = position.GetBeginPos()
        let localVariable = createAutoVariable(scope, name, diFile, begin.line, diType, true, flags, 0u32)
        let location = unsafe {
            LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, begin.line, begin.column, scope,
                LLVMNullMetadata())
        }
        insertDeclare(value, localVariable, createExpression(expr), location, curBB)
    }

    // Mirrors CodeGen/DIBuilder.cpp:368-378 DIBuilder::EmitGenericDeclare.
    public func EmitGenericDeclare(genericTy: ArenaTypeRef, arg: LLVMValueRef,
        curBB: LLVMBasicBlockRef, index: Int64): Unit {
        if (raw.isNull()) { return }
        let parent = unsafe { LLVMGetBasicBlockParent(curBB) }
        let scope = unsafe { LLVMGetSubprogram(parent) }
        let name = "$G_${index}"
        let ty = createTypedef(CreateRefType(), genericTy.GetSrcCodeIdentifier(), defaultFile, 0u32, compileUnit)
        let localVariable = createAutoVariable(scope, name, defaultFile, 0u32, ty, true, FlagArtificial, 0u32)
        let location = unsafe {
            LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, 0u32, 0u32, scope, LLVMNullMetadata())
        }
        insertDeclare(arg, localVariable, createExpression(ArrayList<UInt64>()), location, curBB)
    }

    private func CreateParameter(debugNode: ArenaExpr, curBB: LLVMBasicBlockRef, pointerWrapper: Bool): Unit {
        let isEnv = debugNode.DebugName() == "$env"
        let paraTy = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        if (isEnv && IsObject(paraTy.decls.interner, paraTy.id)) {
            return
        }
        let parent = unsafe { LLVMGetBasicBlockParent(curBB) }
        CJC_ASSERT(!parent.isNull())
        let scope = unsafe { LLVMGetSubprogram(parent) }
        let expr = ArrayList<UInt64>()
        let position = debugNode.GetDebugLocation()
        let file = GetOrCreateFile(position)
        var diType = GetOrCreateType(paraTy, isReadOnly: true)
        var name = debugNode.DebugName()
        let llvmValue = cgMod.GetMappedCGValue(debugNode.Operand(0)).GetRawValue()
        if (name == "this") {
            let isTrivialEnum = paraTy.IsEnum() &&
                paraTy.GetEnumDef().IsAllCtorsTrivial()
            let isSizeableGenericStruct = paraTy.IsStruct() &&
                cgMod.GetArenaCGType(paraTy).GetSize().isSome() && paraTy.IsGenericRelated()
            if ((!isTrivialEnum && !isSizeableGenericStruct) || pointerWrapper) {
                expr.add(DW_OP_deref)
            }
            let flag = FlagObjectPointer | FlagArtificial
            let localVariable = createParameterVariable(scope, name, 1u32, file, 0u32, diType, true, flag)
            let location = unsafe {
                LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, 0u32, 0u32, scope,
                    LLVMNullMetadata())
            }
            insertDeclare(llvmValue, localVariable, createExpression(expr), location, curBB)
        } else {
            let isRefEnum = paraTy.IsEnum() &&
                !paraTy.GetEnumDef().IsAllCtorsTrivial() &&
                !IsReferenceType(paraTy, cgMod)
            let isTrivialEnum = paraTy.IsEnum() &&
                paraTy.GetEnumDef().IsAllCtorsTrivial()
            let isSizeableGenericStruct = paraTy.IsStruct() &&
                cgMod.GetArenaCGType(paraTy).GetSize().isSome() && paraTy.IsGenericRelated()
            let isPointerType = IsReferenceType(paraTy, cgMod) || paraTy.IsStruct() || isRefEnum ||
                paraTy.IsVArray() || paraTy.IsTuple() || paraTy.IsGeneric()
            if (!isTrivialEnum && !isSizeableGenericStruct && isPointerType) {
                let cgType = cgMod.GetArenaCGType(paraTy)
                let isRefOption = paraTy.IsEnum() && (cgType.IsOptionLikeRef() ||
                    cgType.IsOptionLikeT())
                if (isEnv) {
                    diType = CreatePointerType(diType)
                } else if (!isRefOption) {
                    expr.add(DW_OP_deref)
                }
            } else if (pointerWrapper) {
                expr.add(DW_OP_deref)
            }
            name = if (isEnv) { "$CapturedVars" } else { name }
            let localVariable = createParameterVariable(scope, name, UInt32(paramNo), file,
                unsafe { LLVMDISubprogramGetLine(scope) }, diType, true, FlagZero)
            let begin = position.GetBeginPos()
            let location = unsafe {
                LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, begin.line, begin.column, scope,
                    LLVMNullMetadata())
            }
            insertDeclare(llvmValue, localVariable, createExpression(expr), location, curBB)
        }
        paramNo++
    }

    func createExpression(expr: ArrayList<UInt64>): LLVMMetadataRef {
        if (expr.isEmpty()) {
            return unsafe { LLVMDIBuilderCreateExpression(raw, CPointer<UInt64>(), 0) }
        }
        var result = LLVMNullMetadata()
        try (data = LibC.malloc<UInt64>(count: expr.size).asResource()) {
            for (index in 0..expr.size) {
                unsafe { (data.value + index).write(expr[index]) }
            }
            result = unsafe { LLVMDIBuilderCreateExpression(raw, data.value, UIntNative(expr.size)) }
        }
        return result
    }

    private func createAutoVariable(scope: LLVMMetadataRef, name: String, file: LLVMMetadataRef, lineNo: UInt32,
        ty: LLVMMetadataRef, alwaysPreserve: Bool, flags: UInt32, alignInBits: UInt32): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateAutoVariable(raw, scope, nameCString.value, UIntNative(name.size), file, lineNo,
                    ty, if (alwaysPreserve) { 1 } else { 0 }, flags, alignInBits)
            }
        }
        return result
    }

    private func createParameterVariable(scope: LLVMMetadataRef, name: String, argNo: UInt32,
        file: LLVMMetadataRef, lineNo: UInt32, ty: LLVMMetadataRef, alwaysPreserve: Bool,
        flags: UInt32): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe {
                LLVMDIBuilderCreateParameterVariable(raw, scope, nameCString.value, UIntNative(name.size), argNo,
                    file, lineNo, ty, if (alwaysPreserve) { 1 } else { 0 }, flags)
            }
        }
        return result
    }

    private func insertDeclare(storage: LLVMValueRef, varInfo: LLVMMetadataRef, expr: LLVMMetadataRef,
        debugLoc: LLVMMetadataRef, block: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMSelfhostDIBuilderInsertDeclareAtEnd(raw, storage, varInfo, expr, debugLoc, block) }
    }

    public func CreateDILoc(chirNode: ArenaExpr, removable!: Bool = false): LLVMMetadataRef {
        if (raw.isNull()) { return LLVMNullMetadata() }
        CJC_ASSERT(enabled || enableLineInfo)
        let currentBB = chirNode.ParentBlock()
        let rawBB = chirNode.state.mappedBlocks[Int64(currentBB)] ?? return LLVMNullMetadata()
        return CreateDILoc(rawBB, chirNode.GetDebugLocation(), chirNode.Kind(), Some(chirNode.TopLevelFunc()),
            removable: removable)
    }

    func CreateDILoc(rawBB: LLVMBasicBlockRef, position: DebugLocation, kind: ExprKind,
        parent: Option<ArenaFunction>, removable!: Bool = false): LLVMMetadataRef {
        if (raw.isNull()) { return LLVMNullMetadata() }
        let function = unsafe { LLVMGetBasicBlockParent(rawBB) }
        let subprogram = unsafe { LLVMGetSubprogram(function) }
        if (subprogram.isNull()) {
            return LLVMNullMetadata()
        }
        if (removable && position.IsInvalidPos()) {
            return LLVMNullMetadata()
        }
        needSubprogram = true
        let scope = GetOrCreateScope(position, subprogram)
        if (let Some(parentFunc) <- parent) {
            if (parentFunc.GetFuncKind() == FuncKind.DEFAULT_PARAMETER_FUNC) {
                return HandleDefaultParamLocation(position, kind, scope)
            }
        }
        let begin = position.GetBeginPos()
        return unsafe {
            LLVMSelfhostDILocationGet(cgMod.GetLLVMContext().raw, begin.line, begin.column, scope,
                LLVMNullMetadata(), !begin.IsLegal())
        }
    }

    public func CreateDILoc(line: UInt32, column: UInt32): LLVMMetadataRef {
        let scope = if (!namespaceScope.isNull()) {
            namespaceScope
        } else {
            compileUnit
        }
        if (scope.isNull()) {
            return LLVMNullMetadata()
        }
        return unsafe {
            LLVMDIBuilderCreateDebugLocation(cgMod.GetLLVMContext().raw, line, column, scope, LLVMNullMetadata())
        }
    }

    private func HandleDefaultParamLocation(position: DebugLocation, kind: ExprKind,
        scope: LLVMMetadataRef): LLVMMetadataRef {
        let isApply = kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY
        if (!position.GetBeginPos().IsZero() && isApply) {
            curLocation = Position(position.GetBeginPos().line, position.GetBeginPos().column)
        }
        return unsafe {
            LLVMSelfhostDILocationGet(cgMod.GetLLVMContext().raw, curLocation.line, curLocation.column, scope,
                LLVMNullMetadata(), false)
        }
    }

    private func GetOrCreateScope(position: DebugLocation, subprogram: LLVMMetadataRef): LLVMMetadataRef {
        let scopeInfo = position.GetScopeInfo()
        if (scopeInfo.size > 1) {
            curScope = GetOrCreateLexicalScope(position, subprogram, scopeInfo)
            return curScope
        }
        if (scopeInfo.size == 1) {
            curScope = subprogram
        }
        return if (scopeInfo.isEmpty() && !curScope.isNull()) { curScope } else { subprogram }
    }

    private func GetOrCreateLexicalScope(position: DebugLocation, subprogram: LLVMMetadataRef,
        scopeInfo: ArrayList<Int64>): LLVMMetadataRef {
        var parent = subprogram
        let begin = position.GetBeginPos()
        for (i in 1..scopeInfo.size) {
            let key = LexicalBlockKey(scopeInfo[0], parent.toUIntNative(), scopeInfo[i])
            if (let Some(existing) <- lexicalBlocks.get(key)) {
                parent = existing
            } else {
                parent = unsafe {
                    LLVMDIBuilderCreateLexicalBlock(raw, parent, LLVMDIScopeGetFile(subprogram), begin.line, begin.column)
                }
                lexicalBlocks[key] = parent
            }
        }
        return parent
    }
}
