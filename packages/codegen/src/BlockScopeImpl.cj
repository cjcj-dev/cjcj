package cjcj::codegen

public class CodeGenBlockScope <: Resource {
    private let irBuilder: IRBuilder2
    private let oldBlock: LLVMBasicBlockRef
    private var closed: Bool = false

    public init(irBuilder: IRBuilder2, llvmBlock: LLVMBasicBlockRef) {
        this.irBuilder = irBuilder
        oldBlock = irBuilder.GetInsertBlock()
        irBuilder.SetInsertPoint(llvmBlock)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        irBuilder.SetInsertPoint(oldBlock)
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

public class CodeGenFunctionScope <: Resource {
    private let blockScope: CodeGenBlockScope
    private var closed: Bool = false

    public init(irBuilder: IRBuilder2, function: LLVMValueRef) {
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(function) }
        if (entryBlock.isNull()) {
            throw IllegalStateException("LLVM function has no entry block for CodeGenFunctionScope")
        }
        blockScope = CodeGenBlockScope(irBuilder, entryBlock)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        blockScope.close()
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

public class CodeGenUnwindBlockScope <: Resource {
    private let cgMod: CGModule
    private var closed: Bool = false

    public init(cgMod: CGModule, unwindBlock: LLVMBasicBlockRef) {
        this.cgMod = cgMod
        cgMod.GetCGContext().PushUnwindBlockStack(unwindBlock)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        cgMod.GetCGContext().PopUnwindBlockStack()
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}
