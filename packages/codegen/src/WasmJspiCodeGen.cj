package cjcj::codegen

import std.collection.{ArrayList, HashMap}
import cjcj::option.{WasmJsBinding, WasmJsInterop}

// Compiler half of the multi-stack JSPI ABI (runtime/src/wasm/JSPI.md).
// Export stubs and import adapters run on the caller's stack and must stay
// frameless: no alloca, handle conversion or managed value may appear in them.
// An invocation block carries the owner, the arguments and the result.
class WasmJspiLowering {
    private let context: LLVMContextHandle
    private let i32: LLVMTypeRef
    private let ptr: LLVMTypeRef
    private let nothing: LLVMTypeRef
    private let threaded = HashMap<String, LLVMValueRef>()

    WasmJspiLowering(private let module: LLVMModuleHandle, private let ir: LLVMBuilderRef, private let label: CString) {
        context = module.context.getOrThrow()
        i32 = unsafe { LLVMInt32TypeInContext(context.raw) }
        ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context.raw), 0u32) }
        nothing = unsafe { LLVMVoidTypeInContext(context.raw) }
    }

    // Returns the owner-carrying clone when the export can reach a suspending import.
    func Threaded(symbol: String): Option<LLVMValueRef> { threaded.get(symbol) }

    func LowerImports(model: WasmJsInterop): Unit {
        let imports = ArrayList<(LLVMValueRef, LLVMValueRef, LLVMValueRef, LLVMValueRef)>()
        let roots = ArrayList<(String, LLVMValueRef)>()
        for (binding in model.bindings where binding.suspends) {
            let target = named(binding.targetName)
            if (target.isNull()) { continue }
            let declared = unsafe { LLVMIsDeclaration(target) } != 0
            if (binding.kind == "import") {
                if (!declared) { continue }
                let adapter = define(binding.symbol + ".jspi.adapter", nothing, [ptr])
                AddFnStringAttr(adapter, "cj-wasm-frameless")
                imports.add((target, adapter,
                    emitImport(target, adapter, binding.symbol + ".jspi.fiber", true),
                    emitImport(target, adapter, binding.symbol + ".jspi.legacy", false)))
            } else if (binding.kind == "func" && !declared &&
                unsafe { LLVMGetLinkage(target) } != LLVMLinkageValue(LLVMLinkage.AvailableExternally)) {
                roots.add((binding.symbol, target))
            }
        }
        try (rootRefs = LibC.malloc<LLVMValueRef>(count: roots.size + 1).asResource(),
            importRefs = LibC.malloc<LLVMValueRef>(count: imports.size + 1).asResource(),
            fiberRefs = LibC.malloc<LLVMValueRef>(count: imports.size + 1).asResource(),
            legacyRefs = LibC.malloc<LLVMValueRef>(count: imports.size + 1).asResource()) {
            unsafe {
                for (i in 0..roots.size) { (rootRefs.value + i).write(roots[i][1]) }
                for (i in 0..imports.size) {
                    (importRefs.value + i).write(imports[i][0])
                    (fiberRefs.value + i).write(imports[i][2])
                    (legacyRefs.value + i).write(imports[i][3])
                }
                LLVMSelfhostThreadJspiOwner(module.raw, rootRefs.value, UInt32(roots.size), importRefs.value,
                    fiberRefs.value, legacyRefs.value, UInt32(imports.size))
                for (i in 0..roots.size) {
                    let owned = (rootRefs.value + i).read()
                    if (owned.toUIntNative() != roots[i][1].toUIntNative()) { threaded[roots[i][0]] = owned }
                }
            }
        }
        // Whatever still names the raw import has no owner. The legacy path
        // traps there instead of suspending a fiber it cannot identify.
        for ((target, adapter, _, legacy) in imports) {
            unsafe { LLVMReplaceAllUsesWith(target, legacy) }
            emitForward(target, adapter, false)
        }
    }

    // `inner` holds the managed body. Its last parameter is the owner when `owned`.
    func EmitExport(inner: LLVMValueRef, symbol: String, suspends: Bool, owned: Bool): LLVMValueRef {
        let (params, result) = signature(inner, owned)
        let block = blockType(params, result)
        let run = define(symbol + ".jspi.run", nothing, [ptr])
        emitForward(inner, run, owned)

        if (!suspends) {
            return emitOrdinaryExport(run, symbol, params, result, block)
        }

        let guarded = define(symbol + ".jspi.guarded", nothing, [ptr])
        let body = define(symbol + ".jspi.body", nothing, [ptr, ptr])
        unsafe {
            start(guarded)
            // On the fiber: release covers handle conversion and the reactor scope too.
            let data = LLVMGetParam(guarded, 0u32)
            enterReactor(guarded, run, data, LLVMBuildLoad2(ir, ptr, field(block, data, 0), label))
            LLVMBuildRetVoid(ir)
            start(body)
            let frame = LLVMGetParam(body, 1u32)
            LLVMBuildStore(ir, LLVMGetParam(body, 0u32), field(block, frame, 0))
            call(runtime("cjw_call_with_cleanup", nothing, [ptr, ptr, ptr]), [guarded, frame, release()])
            LLVMBuildRetVoid(ir)

            let stub = define(symbol, result, params.toArray(), exported: true)
            AddFnStringAttr(stub, "cj-wasm-frameless")
            start(stub)
            // Reject unready/disposed reactors before allocating the call block or slab.
            guardReactorReady(stub)
            let size = LLVMBuildTrunc(ir, LLVMSizeOf(block), i32, label)
            let heapData = call(runtime("malloc", ptr, [i32]), [size])
            let ready = append(stub)
            let failed = append(stub)
            LLVMBuildCondBr(ir, LLVMBuildICmp(ir, INT_EQ, heapData, LLVMConstNull(ptr), label), failed, ready)
            LLVMPositionBuilderAtEnd(ir, failed)
            call(runtime("llvm.trap", nothing, []), [])
            LLVMBuildUnreachable(ir)
            LLVMPositionBuilderAtEnd(ir, ready)
            for (i in 0..params.size) { LLVMBuildStore(ir, LLVMGetParam(stub, UInt32(i)), field(block, heapData, i + 1)) }
            call(runtime("cjw_jspi_entry", nothing, [ptr, ptr]), [body, heapData])
            let value = if (isVoid(result)) { LLVMNullValue() }
                else { LLVMBuildLoad2(ir, result, field(block, heapData, params.size + 1), label) }
            call(runtime("free", nothing, [ptr]), [heapData])
            if (isVoid(result)) { LLVMBuildRetVoid(ir) } else { LLVMBuildRet(ir, value) }
            return stub
        }
    }

    // Ordinary exports stay frameless in the exported stub, reject synchronous
    // reentry while a fiber is active before allocating any frame or heap block,
    // and pass arguments on the host stack inside a noinline helper so rejection
    // or unwinding can never leak heap memory.
    private func emitOrdinaryExport(run: LLVMValueRef, symbol: String, params: ArrayList<LLVMTypeRef>,
        result: LLVMTypeRef, block: LLVMTypeRef): LLVMValueRef {
        let host = define(symbol + ".jspi.host", result, params.toArray())
        AddFnAttr(host, "noinline")
        unsafe {
            start(host)
            let data = if (params.isEmpty() && isVoid(result)) { LLVMConstNull(ptr) }
                else { LLVMBuildAlloca(ir, block, label) }
            for (i in 0..params.size) { LLVMBuildStore(ir, LLVMGetParam(host, UInt32(i)), field(block, data, i + 1)) }
            enterReactor(host, run, data, LLVMNullValue())
            if (isVoid(result)) { LLVMBuildRetVoid(ir) }
            else { LLVMBuildRet(ir, LLVMBuildLoad2(ir, result, field(block, data, params.size + 1), label)) }

            let stub = define(symbol, result, params.toArray(), exported: true)
            AddFnStringAttr(stub, "cj-wasm-frameless")
            start(stub)
            let limit = call(runtime("cjw_jspi_stack_limit", i32, []), [])
            let fiberActive = LLVMBuildICmp(ir, INT_NE, limit, LLVMConstNull(i32), label)
            let trapBB = append(stub)
            let checkReactor = append(stub)
            LLVMBuildCondBr(ir, fiberActive, trapBB, checkReactor)
            LLVMPositionBuilderAtEnd(ir, trapBB)
            call(runtime("llvm.trap", nothing, []), [])
            LLVMBuildUnreachable(ir)
            LLVMPositionBuilderAtEnd(ir, checkReactor)
            guardReactorReady(stub)
            let forwardArgs = ArrayList<LLVMValueRef>()
            for (i in 0..params.size) { forwardArgs.add(LLVMGetParam(stub, UInt32(i))) }
            let value = call(host, forwardArgs.toArray())
            if (isVoid(result)) { LLVMBuildRetVoid(ir) } else { LLVMBuildRet(ir, value) }
            return stub
        }
    }

    // Traps on INITIALIZING (1), FAILED (3), or DISPOSED (4) before allocating.
    // State 0 (UNINIT, executable mode) and 2 (READY) proceed.
    private unsafe func guardReactorReady(fn: LLVMValueRef): Unit {
        let state = call(runtime("cjw_reactor_state", i32, []), [])
        let notUninit = LLVMBuildICmp(ir, INT_NE, state, LLVMConstNull(i32), label)
        let notReady = LLVMBuildICmp(ir, INT_NE, state, LLVMConstInt(i32, 2u64, 0), label)
        let bad = LLVMBuildAnd(ir, notUninit, notReady, label)
        let fail = append(fn)
        let ok = append(fn)
        LLVMBuildCondBr(ir, bad, fail, ok)
        LLVMPositionBuilderAtEnd(ir, fail)
        call(runtime("cjw_reactor_fail_initialization", nothing, []), [])
        call(runtime("llvm.trap", nothing, []), [])
        LLVMBuildUnreachable(ir)
        LLVMPositionBuilderAtEnd(ir, ok)
    }

    // Executables never initialize the library reactor, so state 0 calls directly.
    private unsafe func enterReactor(fn: LLVMValueRef, target: LLVMValueRef, data: LLVMValueRef, owner: LLVMValueRef): Unit {
        let state = call(runtime("cjw_reactor_state", i32, []), [])
        let direct = append(fn)
        let reactor = append(fn)
        let done = append(fn)
        LLVMBuildCondBr(ir, LLVMBuildICmp(ir, INT_EQ, state, LLVMConstNull(i32), label), direct, reactor)
        LLVMPositionBuilderAtEnd(ir, direct)
        call(target, [data])
        LLVMBuildBr(ir, done)
        LLVMPositionBuilderAtEnd(ir, reactor)
        if (owner.isNull()) { call(runtime("cjw_reactor_call", nothing, [ptr, ptr]), [target, data]) }
        else { call(runtime("cjw_reactor_fiber_call", nothing, [ptr, ptr, ptr]), [owner, target, data]) }
        LLVMBuildBr(ir, done)
        LLVMPositionBuilderAtEnd(ir, done)
    }

    // The stub reads the result after a normal return, so only unwinding frees here.
    private unsafe func release(): LLVMValueRef {
        let known = named("cjw_js.release")
        if (!known.isNull()) { return known }
        let saved = LLVMGetInsertBlock(ir)
        let fn = define("cjw_js.release", nothing, [ptr, i32])
        start(fn)
        let unwinding = append(fn)
        let done = append(fn)
        LLVMBuildCondBr(ir, LLVMBuildICmp(ir, INT_EQ, LLVMGetParam(fn, 1u32), LLVMConstNull(i32), label), done, unwinding)
        LLVMPositionBuilderAtEnd(ir, unwinding)
        call(runtime("free", nothing, [ptr]), [LLVMGetParam(fn, 0u32)])
        LLVMBuildBr(ir, done)
        LLVMPositionBuilderAtEnd(ir, done)
        LLVMBuildRetVoid(ir)
        LLVMPositionBuilderAtEnd(ir, saved)
        return fn
    }

    // The block lives on the calling stack, which stays parked until settlement.
    private func emitImport(target: LLVMValueRef, adapter: LLVMValueRef, name: String, owned: Bool): LLVMValueRef {
        let (params, result) = signature(target, false)
        let block = blockType(params, result)
        let types = ArrayList<LLVMTypeRef>(params)
        if (owned) { types.add(ptr) }
        let fn = define(name, result, types.toArray())
        unsafe {
            start(fn)
            let data = LLVMBuildAlloca(ir, block, label)
            for (i in 0..params.size) { LLVMBuildStore(ir, LLVMGetParam(fn, UInt32(i)), field(block, data, i + 1)) }
            if (owned) {
                call(runtime("cjw_jspi_fiber_call", nothing, [ptr, ptr, ptr]),
                    [LLVMGetParam(fn, UInt32(params.size)), adapter, data])
            } else {
                call(runtime("cjw_jspi_call", nothing, [ptr, ptr]), [adapter, data])
            }
            if (isVoid(result)) { LLVMBuildRetVoid(ir) }
            else { LLVMBuildRet(ir, LLVMBuildLoad2(ir, result, field(block, data, params.size + 1), label)) }
        }
        return fn
    }

    // fn(block): load the arguments, call target, store the result.
    private func emitForward(target: LLVMValueRef, fn: LLVMValueRef, owned: Bool): Unit {
        let (params, result) = signature(target, owned)
        let block = blockType(params, result)
        unsafe {
            start(fn)
            let data = LLVMGetParam(fn, 0u32)
            let args = ArrayList<LLVMValueRef>()
            for (i in 0..params.size) { args.add(LLVMBuildLoad2(ir, params[i], field(block, data, i + 1), label)) }
            if (owned) { args.add(LLVMBuildLoad2(ir, ptr, field(block, data, 0), label)) }
            let value = call(target, args.toArray())
            if (!isVoid(result)) { LLVMBuildStore(ir, value, field(block, data, params.size + 1)) }
            LLVMBuildRetVoid(ir)
        }
    }

    private func signature(fn: LLVMValueRef, owned: Bool): (ArrayList<LLVMTypeRef>, LLVMTypeRef) {
        let ty = unsafe { LLVMGlobalGetValueType(fn) }
        let count = Int64(unsafe { LLVMCountParamTypes(ty) }) - (if (owned) { 1 } else { 0 })
        let params = ArrayList<LLVMTypeRef>()
        for (i in 0..count) {
            let param = unsafe { LLVMTypeOf(LLVMGetParam(fn, UInt32(i))) }
            // A managed reference would be invisible to the collector in the block.
            if (unsafe { LLVMGetTypeKind(param) == LLVMGetTypeKind(ptr) && LLVMGetPointerAddressSpace(param) != 0u32 }) {
                throw IllegalStateException("wasm32-js: managed reference in a stack-switching boundary")
            }
            params.add(param)
        }
        return (params, unsafe { LLVMGetReturnType(ty) })
    }

    private func blockType(params: ArrayList<LLVMTypeRef>, result: LLVMTypeRef): LLVMTypeRef {
        let fields = ArrayList<LLVMTypeRef>([ptr])
        fields.add(all: params)
        if (!isVoid(result)) { fields.add(result) }
        var block = LLVMNullType()
        try (buffer = LibC.malloc<LLVMTypeRef>(count: fields.size).asResource()) {
            for (i in 0..fields.size) { unsafe { (buffer.value + i).write(fields[i]) } }
            block = unsafe { LLVMStructTypeInContext(context.raw, buffer.value, UInt32(fields.size), 0) }
        }
        return block
    }

    private unsafe func field(block: LLVMTypeRef, data: LLVMValueRef, index: Int64): LLVMValueRef {
        LLVMBuildStructGEP2(ir, block, data, UInt32(index), label)
    }

    private func isVoid(ty: LLVMTypeRef): Bool { unsafe { LLVMGetTypeKind(ty) == LLVMGetTypeKind(nothing) } }

    private func named(name: String): LLVMValueRef {
        var fn = LLVMNullValue()
        try (text = unsafe { LibC.mallocCString(name) }.asResource()) {
            fn = unsafe { LLVMGetNamedFunction(module.raw, text.value) }
        }
        return fn
    }

    private func define(name: String, result: LLVMTypeRef, params: Array<LLVMTypeRef>, exported!: Bool = false): LLVMValueRef {
        let ty = ArenaCGType.GetCodeGenFunctionType(context, result, ArrayList<LLVMTypeRef>(params))
        var fn = LLVMNullValue()
        try (text = unsafe { LibC.mallocCString(name) }.asResource()) {
            fn = unsafe { LLVMAddFunction(module.raw, text.value, ty) }
        }
        if (!exported) { unsafe { LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.Internal)) } }
        return fn
    }

    private func runtime(name: String, result: LLVMTypeRef, params: Array<LLVMTypeRef>): LLVMValueRef {
        let known = named(name)
        return if (known.isNull()) { define(name, result, params, exported: true) } else { known }
    }

    private unsafe func append(fn: LLVMValueRef): LLVMBasicBlockRef { LLVMAppendBasicBlockInContext(context.raw, fn, label) }

    private unsafe func start(fn: LLVMValueRef): Unit { LLVMPositionBuilderAtEnd(ir, append(fn)) }

    private func call(fn: LLVMValueRef, args: Array<LLVMValueRef>): LLVMValueRef {
        var result = LLVMNullValue()
        try (buffer = LibC.malloc<LLVMValueRef>(count: args.size + 1).asResource()) {
            unsafe {
                for (i in 0..args.size) { (buffer.value + i).write(args[i]) }
                result = LLVMBuildCall2(ir, LLVMGlobalGetValueType(fn), fn, buffer.value, UInt32(args.size), label)
            }
        }
        return result
    }

    private static const INT_EQ: Int32 = 32
    private static const INT_NE: Int32 = 33
}
