package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.*
import std.env.getVariable
import std.fs.{Directory, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@Test
class OpaquePointerCodeGenTest {
    private func Module(b: CHIRBuilder, pkg: Package): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let context = TestCodeGenContext(CHIRData(b.context, pkg), options, false, DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context)
    }

    private func VerifiedIR(module: CGModule): String {
        module.FinalizeDebugInfo()
        let handle = module.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(handle)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return handle.PrintToString()
    }

    @TestCase
    func defaultContextEmitsOpaquePointerIR(): Unit {
        try (context = LLVMContextHandle.Create(),
            module = LLVMModuleHandle.Create("default_pointers", context),
            name = unsafe { LibC.mallocCString("slot") }.asResource()) {
            let byte = unsafe { LLVMInt8TypeInContext(context.raw) }
            let pointer = unsafe { LLVMPointerType(byte, 0u32) }
            unsafe { LLVMAddGlobal(module.raw, pointer, name.value) }
            let declaration = module.PrintToString().split("\n").filter({ line => line.startsWith("@slot =") }).toArray()
            @Assert(declaration.size, 1)
            @Expect(declaration[0], "@slot = external global ptr")
        }
    }

    @TestCase
    func opaquePointerComparison(): Unit {
        try (context = LLVMContextHandle.Create()) {
            let i8 = unsafe { LLVMInt8TypeInContext(context.raw) }
            let i64 = unsafe { LLVMInt64TypeInContext(context.raw) }
            let left = unsafe { LLVMPointerType(i8, 0u32) }
            let right = unsafe { LLVMPointerType(i64, 0u32) }
            let managed = unsafe { LLVMPointerType(i8, 1u32) }
            @Expect(unsafe { LLVMPointerTypeIsOpaque(left) } != 0)
            @Expect(SameLLVMType(left, right))
            @Expect(SameLLVMType(left, managed), false)
            @Expect(SameLLVMType(unsafe { LLVMArrayType(left, 2u32) }, unsafe { LLVMArrayType(right, 2u32) }))
        }
    }

    @TestCase
    func castFunctionCallRoundTripsBitcode(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_call"))
        let dir = Directory.createTemp(".").toString()
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let word = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            let declTy = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word, word]))
            let callTy = CGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([word]))
            let target = module.GetOrInsertFunction("target", declTy)
            let fn = module.GetOrInsertFunction("caller", CGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let callee = ir.CreateBitCast(target, unsafe { LLVMPointerType(callTy, 0) })
            @Assert(callee.toUIntNative(), target.toUIntNative())
            ir.CreateCall(callee, callTy, ArrayList<LLVMValueRef>([ir.GetInt64(17)]))
            ir.CreateRetVoid()
            module.FinalizeDebugInfo()
            let handle = module.GetLLVMModule().getOrThrow()
            let path = dir + "/call.bc"
            @Assert(LLVMWriteBitcodeToFileChecked(handle, path).ok)
            let dis = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/llvm-dis"
            let (rc, output, error) = executeWithOutput(dis, [path, "-o", "-"])
            @Assert(String.fromUtf8(error), "")
            @Assert(rc, 0)
            @Expect(String.fromUtf8(output).contains("call void @target(i64 17)"))
            @Expect(VerifyModule(handle).ok)
        } finally {
            let _ = removeIfExists(dir, recursive: true)
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func specializedManagedCallUsesCallSiteContract(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_managed")
        let object = b.CreateClassDef(pkg.GetName(), "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        pkg.AddClass(object)
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let signature = c.GetFuncTy(ArrayList<Type>(), c.GetRefTy(objectTy))
            let callTy = (CGType.GetOrCreate(module, signature) as CGFunctionType).getOrThrow()
            let raw = callTy.GetLLVMFunctionType()
            let declTy = CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMGetReturnType(raw) },
                ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let target = module.GetOrInsertFunction("specialized", declTy)
            AddFnStringAttr(target, HAS_WITH_TI_WRAPPER_ATTR)
            let direct = module.GetOrInsertFunction("direct", raw)
            let fn = module.GetOrInsertFunction("caller", raw)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateCallOrInvoke(callTy, direct, ArrayList<CGValue>())
            let casted = ir.CreateBitCast(target, unsafe { LLVMPointerType(raw, 0) })
            let result = ir.CreateCallOrInvoke(callTy, casted, ArrayList<CGValue>())
            ir.CreateRet(result)
            let text = VerifiedIR(module)
            @Expect(text.contains("call ptr addrspace(1) @direct()"))
            @Expect(text.contains('call "cj.repr.ret"="plain_safe" ptr addrspace(1) @specialized()'))
            @Expect(text.contains("@llvm.ptr.annotation.p1("))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func tupleTypeIntrinsicUsesPointerAddressSpace(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_tuple"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
            let ti = unsafe { LLVMConstNull(LLVMPointerType(byte, 0)) }
            let fn = module.GetOrInsertFunction("check", CGType.GetCodeGenFunctionType(ctx, unit))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            for (space in [0u32, 1u32]) {
                let obj = unsafe { LLVMConstNull(LLVMPointerType(byte, space)) }
                ir.CallIntrinsicIsTupleTypeOf(ArrayList<LLVMValueRef>([obj, ti, ti]))
            }
            ir.CreateRetVoid()
            let text = VerifiedIR(module)
            for (suffix in ["p0", "p1"]) {
                @Expect(text.contains("call i1 @llvm.cj.is.tupletype.of." + suffix + "("))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nativeCopyUsesSizeOverload(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let module = Module(b, b.CreatePackage("opaque_copy"))
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "Payload")
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([unsafe { LLVMInt64TypeInContext(ctx.raw) }]))
            let fn = module.GetOrInsertFunction("copy",
                CGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) }))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CallCopyNoRefStruct(ty, ir.CreateEntryAlloca(ty), ir.CreateEntryAlloca(ty), ir.GetInt64(8))
            ir.CreateRetVoid()
            @Expect(VerifiedIR(module).contains("call void @llvm.cj.copy.no.ref.struct.i64("))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func sysvStructCallsCarrySRetAndByValTypes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_abi")
        let record = b.CreateStructDef("opaque_abi", "Record")
        record.SetCStruct(true)
        pkg.AddStruct(record)
        let ty = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(ty)
        let ptr = c.GetCPointerTy(c.GetInt64Ty())
        for (field in ["first", "second", "third"]) { record.AddInstanceVar(MemberVarInfo(field, ptr)) }
        let sig = c.GetFuncTy(ArrayList<Type>([ty, ptr]), ty, isCFunc: true)
        let direct = b.CreateFunction(sig, "external_record")
        direct.EnableAttr(Attribute.FOREIGN)
        let caller = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([sig, ty, ptr]), c.GetVoidTy()), "caller")
        let indirect = b.CreateParameter(sig, INVALID_LOCATION, caller)
        let src = b.CreateParameter(ty, INVALID_LOCATION, caller)
        let addr = b.CreateParameter(ptr, INVALID_LOCATION, caller)
        let group = b.CreateBlockGroup(caller)
        caller.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        let args = FuncCallContext(args: ArrayList<Value>([src, addr]))
        bb.AppendNonTerminatorExpression(b.CreateApply(ty, direct, args, bb))
        bb.AppendNonTerminatorExpression(b.CreateApply(ty, indirect, args, bb))
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg)
        try {
            EmitFunctionIR(module, caller)
            let layout = CGType.GetOrCreate(module, ty).GetLLVMType()
            let decl = module.GetOrInsertCGFunction(direct).GetRawFunction()
            @Expect(GetTypeAttributeValueAtIndex(decl, 1u32, "sret").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(GetTypeAttributeValueAtIndex(decl, 2u32, "byval").getOrThrow().toUIntNative(), layout.toUIntNative())
            @Expect(HasAttributeAtIndex(decl, 3u32, "byval"), false)
            let recordName = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(layout) }).split(" = type")[0]
            let text = VerifiedIR(module)
            let calls = text.split("\n").filter({ line => line.contains("call void") && line.contains("sret(") }).toArray()
            @Expect(calls.size, 3)
            for (call in calls) {
                @Expect(call.contains("sret(" + recordName + ")"))
                @Expect(call.contains("byval(" + recordName + ")"))
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func constantVArrayAndCPointerWriteUseArrayStorage(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage("opaque_varray")
        let int = c.GetInt64Ty()
        let array = c.GetVArrayTy(int, 2u64)
        let ptr = c.GetCPointerTy(array)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([ptr, int]), c.GetVoidTy()), "write_array")
        let dest = b.CreateParameter(ptr, INVALID_LOCATION, fn)
        let index = b.CreateParameter(int, INVALID_LOCATION, fn)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let bb = b.CreateBlock(group)
        group.SetEntryBlock(bb)
        let item = b.CreateConstant(int, IntLiteral(int, 17u64), bb)
        bb.AppendNonTerminatorExpression(item)
        let value = item.GetResult().getOrThrow()
        let literal = b.CreateVArray(array, ArrayList<Value>([value, value]), bb)
        bb.AppendNonTerminatorExpression(literal)
        bb.AppendNonTerminatorExpression(b.CreateIntrinsic(c.GetUnitTy(), IntrisicCallContext(
            kind: IntrinsicKind.CPOINTER_WRITE, instTypeArgs: ArrayList<Type>([array]),
            args: ArrayList<Value>([dest, index, literal.GetResult().getOrThrow()])), bb))
        bb.AppendTerminator(b.CreateExit(None, bb))
        let module = Module(b, pkg)
        try {
            EmitFunctionIR(module, fn)
            let text = VerifiedIR(module)
            @Expect(text.contains("[2 x i64] [i64 17, i64 17]"))
            @Expect(text.contains("getelementptr inbounds [2 x i64], ptr"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func packedGlobalAndAllocaPreserveFieldAlignment(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage("opaque_alignment")
        let module = Module(b, pkg)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ty = GetOrCreateNamedStructType(ctx, "Packed")
            let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
            SetStructTypeBody(ty, ArrayList<LLVMTypeRef>([unsafe { LLVMInt8TypeInContext(ctx.raw) }, i64]), packed: true)
            let global = module.GetOrCreateGlobalVariable(unsafe { LLVMConstNull(ty) }, "packed", true)
            let scalar = module.GetOrCreateGlobalVariable(ir.GetInt64(23), "aligned", true)
            unsafe { LLVMSetAlignment(scalar, 0u32) }
            @Expect(ir.GetAddressAlignment(scalar), 8u32)
            let fn = module.GetOrInsertFunction("copy_field", unsafe {
                LLVMFunctionType(LLVMVoidTypeInContext(ctx.raw), CPointer<LLVMTypeRef>(), 0u32, 0)
            })
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let slot = ir.CreateEntryAlloca(ty)
            unsafe { LLVMSetAlignment(slot, 8u32) }
            @Expect(ir.GetAddressAlignment(slot), 8u32)
            let input = ir.CreateStructGEP(ty, global, 1u32)
            let output = ir.CreateStructGEP(ty, slot, 1u32)
            let load = ir.CreateLoad(i64, input)
            let store = ir.CreateStore(load, output)
            ir.CreateRetVoid()
            @Expect(unsafe { LLVMGetAlignment(load) }, 1u32)
            @Expect(unsafe { LLVMGetAlignment(store) }, 1u32)
            @Expect(VerifiedIR(module).contains("store i64"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
