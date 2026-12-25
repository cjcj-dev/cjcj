package cjcj::codegen

import std.collection.ArrayList
import cjcj::option.{WasmJsBinding, WasmJsInterop}

// Imports can appear in several split modules. Only an owning definition
// emits a thunk. Available-externally inline copies are never owners.
func EmitWasmJsInterop(module: LLVMModuleHandle, model: WasmJsInterop, retain: (String) -> Unit,
    stackSwitching!: Bool = false): Unit {
    let context = module.context.getOrThrow()
    if (stackSwitching) {
        PrepareWasmJsImportsAndHandles(module, model)
        try (ir = LLVMBuilderHandle.Create(context), label = unsafe { LibC.mallocCString("") }.asResource()) {
            let jspi = WasmJspiLowering(module, ir.raw, label.value)
            jspi.LowerImports(model)
            EmitWasmJsBindings(module, model, retain, jspi)
        }
    } else { EmitWasmJsBindings(module, model, retain, None) }
}

// Tag imports and materialize handle-conversion definitions before JSPI owner
// threading so non-suspending imports and runtime handle hooks are not treated
// as cross-package suspending targets.
private func PrepareWasmJsImportsAndHandles(module: LLVMModuleHandle, model: WasmJsInterop): Unit {
    for (binding in model.bindings) {
        if (!binding.kind.startsWith("handle-") && binding.kind != "import" && binding.kind != "env-import") { continue }
        try (name = unsafe { LibC.mallocCString(binding.targetName) }.asResource()) {
            let target = unsafe { LLVMGetNamedFunction(module.raw, name.value) }
            if (target.isNull()) { continue }
            if (binding.kind.startsWith("handle-")) {
                if (unsafe { LLVMIsDeclaration(target) } != 0) {
                    EmitWasmJsHandleConversion(module, target, binding)
                }
            } else {
                AddFnStringAttr(target, "wasm-import-module", attrValue: if (binding.kind == "import") { "cangjie_js" } else { "env" })
                AddFnStringAttr(target, "wasm-import-name", attrValue: binding.symbol)
            }
        }
    }
}

private func EmitWasmJsBindings(module: LLVMModuleHandle, model: WasmJsInterop, retain: (String) -> Unit,
    jspi: Option<WasmJspiLowering>): Unit {
    let context = module.context.getOrThrow()
    for (binding in model.bindings) {
        try (name = unsafe { LibC.mallocCString(binding.targetName) }.asResource()) {
            let accessor = binding.kind == "get" || binding.kind == "set"
            let target = if (accessor) { unsafe { LLVMGetNamedGlobal(module.raw, name.value) } }
                else { unsafe { LLVMGetNamedFunction(module.raw, name.value) } }
            if (target.isNull()) { continue }
            if (binding.kind.startsWith("handle-")) {
                if (unsafe { LLVMIsDeclaration(target) } != 0) {
                    EmitWasmJsHandleConversion(module, target, binding)
                }
                continue
            }
            if (binding.kind == "import" || binding.kind == "env-import") {
                AddFnStringAttr(target, "wasm-import-module", attrValue: if (binding.kind == "import") { "cangjie_js" } else { "env" })
                AddFnStringAttr(target, "wasm-import-name", attrValue: binding.symbol)
                continue
            }
            if (unsafe { LLVMIsDeclaration(target) } != 0 ||
                unsafe { LLVMGetLinkage(target) } == LLVMLinkageValue(LLVMLinkage.AvailableExternally)) { continue }
            try (ir = LLVMBuilderHandle.Create(context),
                symbol = unsafe { LibC.mallocCString(binding.symbol) }.asResource(),
                label = unsafe { LibC.mallocCString("") }.asResource()) {
                let entry = if (let Some(lowering) <- jspi) {
                    if (accessor) {
                        EmitWasmJspiManaged(lowering, binding.symbol) { innerName =>
                            EmitWasmJsAccessor(module, ir.raw, target, binding.kind == "get", innerName, label.value)
                        }
                    } else if (binding.kind == "identity" || binding.kind == "release") {
                        EmitWasmJspiManaged(lowering, binding.symbol) { innerName =>
                            EmitWasmJsLifecycle(module, ir.raw, binding, innerName, label.value)
                        }
                    } else {
                        EmitWasmJspiFunction(module, ir.raw, lowering, target, binding, model.classTypes, label.value)
                    }
                } else if (accessor) {
                    EmitWasmJsAccessor(module, ir.raw, target, binding.kind == "get", symbol.value, label.value)
                } else if (binding.kind == "identity" || binding.kind == "release") {
                    EmitWasmJsLifecycle(module, ir.raw, binding, symbol.value, label.value)
                } else { EmitWasmJsFunction(module, ir.raw, target, binding, model.classTypes, symbol.value, label.value) }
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

// Wrap non-suspending accessor and handle-lifecycle exports through the same
// frameless reactor guard used for ordinary functions.
private func EmitWasmJspiManaged(lowering: WasmJspiLowering, symbol: String,
    buildInner: (CString) -> LLVMValueRef): LLVMValueRef {
    var inner = LLVMNullValue()
    try (name = unsafe { LibC.mallocCString(symbol + ".jspi.managed") }.asResource()) {
        inner = buildInner(name.value)
    }
    unsafe { LLVMSetLinkage(inner, LLVMLinkageValue(LLVMLinkage.Internal)) }
    return lowering.EmitExport(inner, symbol, false, false)
}

// The ordinary thunk becomes the managed body behind a frameless stub.
private func EmitWasmJspiFunction(module: LLVMModuleHandle, ir: LLVMBuilderRef, lowering: WasmJspiLowering,
    target: LLVMValueRef, binding: WasmJsBinding, classes: Array<String>, label: CString): LLVMValueRef {
    let threaded = lowering.Threaded(binding.symbol)
    var inner = LLVMNullValue()
    try (name = unsafe { LibC.mallocCString(binding.symbol + ".jspi.managed") }.asResource()) {
        inner = EmitWasmJsFunction(module, ir, threaded ?? target, binding, classes, name.value, label,
            owned: threaded.isSome())
    }
    unsafe { LLVMSetLinkage(inner, LLVMLinkageValue(LLVMLinkage.Internal)) }
    return lowering.EmitExport(inner, binding.symbol, binding.suspends, threaded.isSome())
}

// An owned target takes the JSPI fiber owner as an extra last parameter.
private func EmitWasmJsFunction(module: LLVMModuleHandle, ir: LLVMBuilderRef, target: LLVMValueRef,
    binding: WasmJsBinding, classes: Array<String>, symbol: CString, label: CString, owned!: Bool = false): LLVMValueRef {
    let managed = unsafe { LLVMGlobalGetValueType(target) }
    let unit = binding.result == "Unit"
    let slot = GetTypeAttributeValueAtIndex(target, 1u32, "sret")
    let offset = if (unit && slot.isSome()) { 1 } else { 0 }
    let count = Int64(unsafe { LLVMCountParamTypes(managed) })
    let last = binding.parameters.size + offset
    if (count != last + (if (owned) { 1 } else { 0 })) {
        throw IllegalStateException("wasm32-js: unexpected parameter layout for " + binding.targetName)
    }
    // Keep a real allocation even for void(void). LLVM receives the exact count.
    var entry = LLVMNullValue()
    try (buffer = LibC.malloc<LLVMTypeRef>(count: count + 1).asResource()) {
        unsafe {
            LLVMGetParamTypes(managed, buffer.value)
            let i32 = LLVMInt32TypeInContext(LLVMGetModuleContext(module.raw))
            for (i in offset..last where classes.contains(binding.parameters[i-offset])) {
                (buffer.value + i).write(i32)
            }
            let result = if (unit) { LLVMVoidTypeInContext(LLVMGetModuleContext(module.raw)) }
                else if (classes.contains(binding.result)) { i32 } else { LLVMGetReturnType(managed) }
            let abi = LLVMFunctionType(result, buffer.value + offset, UInt32(count - offset), 0)
            entry = StartWasmJsEntry(module, ir, abi, symbol, label)
            // LLVMFunctionType copied the types. Refill the same pointer slots with call arguments.
            let args = CPointer<LLVMValueRef>(buffer.value)
            if (offset == 1) { args.write(LLVMBuildAlloca(ir, slot.getOrThrow(), label)) }
            if (owned) { (args + last).write(LLVMGetParam(entry, UInt32(last - offset))) }
            for (i in offset..last) {
                let arg = LLVMGetParam(entry, UInt32(i-offset))
                let typeName = binding.parameters[i-offset]
                let value = if (classes.contains(typeName)) {
                    let obj = WasmJsHandleCall(module, ir, "deref", typeName, arg, label)
                    LLVMBuildPointerCast(ir, obj, LLVMTypeOf(LLVMGetParam(target,UInt32(i))), label)
                } else { arg }
                (args + i).write(value)
            }
            let call = LLVMBuildCall2(ir, managed, target, args, UInt32(count), label)
            if (offset == 1) { AddSRetAttribute(call, slot.getOrThrow()) }
            if (unit) { LLVMBuildRetVoid(ir) }
            else if (classes.contains(binding.result)) {
                LLVMBuildRet(ir, WasmJsHandleCall(module, ir, "acquire", binding.result, call, label))
            } else { LLVMBuildRet(ir, call) }
        }
    }
    return entry
}

// These compiler-synthesized, single-argument declarations are internal to a
// partition. Their parameter or result is a real managed reference.
private func EmitWasmJsHandleConversion(module: LLVMModuleHandle, target: LLVMValueRef, binding: WasmJsBinding): Unit {
    let context = module.context.getOrThrow()
    try (ir = LLVMBuilderHandle.Create(context), label = unsafe { LibC.mallocCString("") }.asResource()) {
        unsafe {
            LLVMSetLinkage(target, LLVMLinkageValue(LLVMLinkage.Internal))
            LLVMPositionBuilderAtEnd(ir.raw, LLVMAppendBasicBlockInContext(context.raw, target, label.value))
            let read = binding.kind == "handle-deref"
            let v = WasmJsHandleCall(module, ir.raw, if (read) { "deref" } else { "acquire" }, binding.result,
                LLVMGetParam(target, 0u32), label.value)
            let ret = LLVMGetReturnType(LLVMGlobalGetValueType(target))
            LLVMBuildRet(ir.raw, if (read) { LLVMBuildPointerCast(ir.raw, v, ret, label.value) } else { v })
        }
    }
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

// The address of a link-once byte distinguishes class kinds across packages
// and codegen partitions without a hash collision or process-global registry.
private unsafe func WasmJsHandleCall(module: LLVMModuleHandle, ir: LLVMBuilderRef, op: String,
    owner: String, value: LLVMValueRef, label: CString): LLVMValueRef {
    let context = module.context.getOrThrow()
    let byte = LLVMInt8TypeInContext(context.raw)
    let ptr = LLVMPointerType(byte, 0u32)
    let i32 = LLVMInt32TypeInContext(context.raw)
    let result = match (op) {
        case "deref" => ptr
        case "release" => LLVMVoidTypeInContext(context.raw)
        case _ => i32
    }
    let ty = ArenaCGType.GetCodeGenFunctionType(context, result, ArrayList<LLVMTypeRef>([
        if (op == "acquire") { ptr } else { i32 }, i32]))
    var call = LLVMNullValue()
    try (name = LibC.mallocCString("cjw_handle_" + op).asResource(),
        tag = LibC.mallocCString("cjw_class_kind_" + owner).asResource(),
        args = LibC.malloc<LLVMValueRef>(count: 2).asResource()) {
        var fn = LLVMGetNamedFunction(module.raw, name.value)
        if (fn.isNull()) { fn = LLVMAddFunction(module.raw, name.value, ty) }
        var kind = LLVMGetNamedGlobal(module.raw, tag.value)
        if (kind.isNull()) {
            kind = LLVMAddGlobal(module.raw, byte, tag.value)
            LLVMSetLinkage(kind, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
            LLVMSetInitializer(kind, LLVMConstNull(byte))
        }
        args.value.write(if (op == "acquire") { LLVMBuildPointerCast(ir, value, ptr, label) } else { value })
        (args.value + 1).write(LLVMBuildPtrToInt(ir, kind, i32, label))
        call = LLVMBuildCall2(ir, ty, fn, args.value, 2u32, label)
    }
    return call
}

private func EmitWasmJsLifecycle(module: LLVMModuleHandle, ir: LLVMBuilderRef, b: WasmJsBinding,
    symbol: CString, label: CString): LLVMValueRef {
    let context = module.context.getOrThrow()
    unsafe {
        let i32 = LLVMInt32TypeInContext(context.raw)
        let release = b.kind == "release"
        let result = if (release) { LLVMVoidTypeInContext(context.raw) } else { i32 }
        let ty = ArenaCGType.GetCodeGenFunctionType(context, result, ArrayList<LLVMTypeRef>([i32]))
        let entry = StartWasmJsEntry(module, ir, ty, symbol, label)
        let object = WasmJsHandleCall(module, ir, if (release) { "release" } else { "deref" },
            b.parameters[0], LLVMGetParam(entry, 0u32), label)
        if (release) { LLVMBuildRetVoid(ir) } else { LLVMBuildRet(ir, LLVMBuildPtrToInt(ir, object, i32, label)) }
        return entry
    }
}
