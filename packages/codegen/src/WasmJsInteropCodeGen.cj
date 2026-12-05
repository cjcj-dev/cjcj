package cjcj::codegen

import cjcj::option.{WasmJsBinding, WasmJsInterop}

// Imports can appear in several split modules. Only an owning definition
// emits a thunk. Available-externally inline copies are never owners.
func EmitWasmJsInterop(module: LLVMModuleHandle, model: WasmJsInterop, retain: (String) -> Unit): Unit {
    let context = module.context.getOrThrow()
    for (binding in model.bindings) {
        try (name = unsafe { LibC.mallocCString(binding.targetName) }.asResource()) {
            let accessor = binding.kind == "get" || binding.kind == "set"
            let target = if (accessor) { unsafe { LLVMGetNamedGlobal(module.raw, name.value) } }
                else { unsafe { LLVMGetNamedFunction(module.raw, name.value) } }
            if (target.isNull()) { continue }
            if (binding.kind == "import") {
                AddFnStringAttr(target, "wasm-import-module", attrValue: "cangjie_js")
                AddFnStringAttr(target, "wasm-import-name", attrValue: binding.symbol)
                continue
            }
            if (unsafe { LLVMIsDeclaration(target) } != 0 ||
                unsafe { LLVMGetLinkage(target) } == LLVMLinkageValue(LLVMLinkage.AvailableExternally)) { continue }
            try (ir = LLVMBuilderHandle.Create(context),
                symbol = unsafe { LibC.mallocCString(binding.symbol) }.asResource(),
                label = unsafe { LibC.mallocCString("") }.asResource()) {
                let entry = if (accessor) {
                    EmitWasmJsAccessor(module, ir.raw, target, binding.kind == "get", symbol.value, label.value)
                } else { EmitWasmJsFunction(module, ir.raw, target, binding, symbol.value, label.value) }
                AddFnStringAttr(entry, "wasm-export-name", attrValue: binding.symbol)
                retain(binding.symbol)
            }
        }
    }
}

private unsafe func StartWasmJsEntry(module: LLVMModuleHandle, ir: LLVMBuilderRef, ty: LLVMTypeRef,
    symbol: CString, label: CString): LLVMValueRef {
    let entry = LLVMAddFunction(module.raw, symbol, ty)
    LLVMPositionBuilderAtEnd(ir, LLVMAppendBasicBlockInContext(LLVMGetModuleContext(module.raw), entry, label))
    return entry
}

private func EmitWasmJsFunction(module: LLVMModuleHandle, ir: LLVMBuilderRef, target: LLVMValueRef,
    binding: WasmJsBinding, symbol: CString, label: CString): LLVMValueRef {
    let managed = unsafe { LLVMGlobalGetValueType(target) }
    let unit = binding.result == "Unit"
    let slot = GetTypeAttributeValueAtIndex(target, 1u32, "sret")
    let offset = if (unit && slot.isSome()) { 1 } else { 0 }
    let count = Int64(unsafe { LLVMCountParamTypes(managed) })
    if (count != binding.parameters.size + offset) {
        throw IllegalStateException("wasm32-js: unexpected parameter layout for " + binding.targetName)
    }
    // Keep a real allocation even for void(void). LLVM receives the exact count.
    var entry = LLVMNullValue()
    try (buffer = LibC.malloc<LLVMTypeRef>(count: count + 1).asResource()) {
        unsafe {
            LLVMGetParamTypes(managed, buffer.value)
            let result = if (unit) { LLVMVoidTypeInContext(LLVMGetModuleContext(module.raw)) }
                else { LLVMGetReturnType(managed) }
            let abi = LLVMFunctionType(result, buffer.value + offset, UInt32(count - offset), 0)
            entry = StartWasmJsEntry(module, ir, abi, symbol, label)
            if (offset == 1) { buffer.value.write(LLVMBuildAlloca(ir, slot.getOrThrow(), label)) }
            for (i in offset..count) { (buffer.value + i).write(LLVMGetParam(entry, UInt32(i - offset))) }
            let call = LLVMBuildCall2(ir, managed, target, buffer.value, UInt32(count), label)
            if (offset == 1) { AddSRetAttribute(call, slot.getOrThrow()) }
            if (unit) { LLVMBuildRetVoid(ir) } else { LLVMBuildRet(ir, call) }
        }
    }
    return entry
}

private func EmitWasmJsAccessor(module: LLVMModuleHandle, ir: LLVMBuilderRef, global: LLVMValueRef,
    getter: Bool, symbol: CString, label: CString): LLVMValueRef {
    let element = unsafe { LLVMGlobalGetValueType(global) }
    var entry = LLVMNullValue()
    try (param = LibC.malloc<LLVMTypeRef>().asResource()) {
        unsafe {
            param.value.write(element)
            let result = if (getter) { element } else { LLVMVoidTypeInContext(LLVMGetModuleContext(module.raw)) }
            let ty = LLVMFunctionType(result, param.value, if (getter) { 0u32 } else { 1u32 }, 0)
            entry = StartWasmJsEntry(module, ir, ty, symbol, label)
            if (getter) {
                LLVMBuildRet(ir, LLVMBuildLoad2(ir, element, global, label))
            } else {
                LLVMBuildStore(ir, LLVMGetParam(entry, 0u32), global)
                LLVMBuildRetVoid(ir)
            }
        }
    }
    return entry
}
