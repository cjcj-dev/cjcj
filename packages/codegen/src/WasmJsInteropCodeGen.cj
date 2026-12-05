package cjcj::codegen

import cjcj::option.{WasmJsBinding, WasmJsInterop}
import std.collection.ArrayList

// Bind declarations in every split module that references them. An export thunk
// belongs only to the module that defines the managed function or global.
func EmitWasmJsInterop(mod: CGModule, model: WasmJsInterop): Unit {
    let module = mod.GetLLVMModule().getOrThrow()
    for (b in model.bindings) {
        try (name = unsafe { LibC.mallocCString(b.targetName) }.asResource()) {
            if (b.kind == "get" || b.kind == "set") {
                let global = unsafe { LLVMGetNamedGlobal(module.raw, name.value) }
                if (!global.isNull() && unsafe { LLVMIsDeclaration(global) } == 0) {
                    EmitWasmJsAccessor(mod, b, global)
                }
            } else {
                let fn = unsafe { LLVMGetNamedFunction(module.raw, name.value) }
                if (fn.isNull()) { continue }
                if (b.kind == "import") {
                    AddFnStringAttr(fn, "wasm-import-module", attrValue: "cangjie_js")
                    AddFnStringAttr(fn, "wasm-import-name", attrValue: b.symbol)
                } else if (unsafe { LLVMIsDeclaration(fn) } == 0) {
                    EmitWasmJsFunction(mod, b, fn)
                }
            }
        }
    }
}

private func ExportWasmJsEntry(mod: CGModule, b: WasmJsBinding, ret: LLVMTypeRef,
    args: ArrayList<LLVMTypeRef>): LLVMValueRef {
    let entry = mod.GetOrInsertFunction(b.symbol, CGType.GetCodeGenFunctionType(mod.GetLLVMContext(), ret, args))
    AddFnStringAttr(entry, "wasm-export-name", attrValue: b.symbol)
    mod.GetCGContext().AddLLVMUsedVars(b.symbol)
    return entry
}

private func EmitWasmJsFunction(mod: CGModule, b: WasmJsBinding, fn: LLVMValueRef): Unit {
    let unit = b.result == "Unit"
    let unitSlot = unit && unsafe { LLVMCountParams(fn) } == UInt32(b.parameters.size + 1)
    let ret = if (unit) { unsafe { LLVMVoidTypeInContext(mod.GetLLVMContext().raw) } }
        else { unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(fn)) } }
    let types = ArrayList<LLVMTypeRef>()
    let offset = if (unitSlot) { 1u32 } else { 0u32 }
    for (i in 0..b.parameters.size) {
        types.add(unsafe { LLVMTypeOf(LLVMGetParam(fn, UInt32(i) + offset)) })
    }
    let entry = ExportWasmJsEntry(mod, b, ret, types)
    try (ir = IRBuilder2(mod)) {
        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(entry, "entry"))
        let args = ArrayList<LLVMValueRef>()
        if (unitSlot) { args.add(ir.CreateEntryAlloca(CGType.GetUnitType(mod.GetLLVMContext()))) }
        for (i in 0..types.size) { args.add(unsafe { LLVMGetParam(entry, UInt32(i)) }) }
        let call = ir.CreateCallOrInvoke(fn, args)
        if (unit) { ir.CreateRetVoid() } else { let _ = ir.CreateRet(call) }
    }
}

private func EmitWasmJsAccessor(mod: CGModule, b: WasmJsBinding, global: LLVMValueRef): Unit {
    let ty = unsafe { LLVMGlobalGetValueType(global) }
    let types = ArrayList<LLVMTypeRef>()
    let get = b.kind == "get"
    if (!get) { types.add(ty) }
    let ret = if (get) { ty } else { unsafe { LLVMVoidTypeInContext(mod.GetLLVMContext().raw) } }
    let entry = ExportWasmJsEntry(mod, b, ret, types)
    try (ir = IRBuilder2(mod)) {
        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(entry, "entry"))
        if (get) { let _ = ir.CreateRet(ir.CreateLoad(ty, global)) }
        else {
            let _ = ir.CreateStore(unsafe { LLVMGetParam(entry, 0u32) }, global)
            ir.CreateRetVoid()
        }
    }
}
