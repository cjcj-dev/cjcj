package cjcj::chir

import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::flatbuffers.DetachedBuffer
import cjcj::utils.{FileUtil, OverflowStrategy}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func WireBytes(buffer: DetachedBuffer): Array<UInt8> {
    try {
        return Array<UInt8>(buffer.size, { i => unsafe { buffer.GetBufferPointer().read(i) } })
    } finally { buffer.close() }
}

private class WireFixture {
    let b = CHIRBuilder(CHIRContext())
    let pkg: Package
    let intTy: Type
    let fn: Function
    let group: BlockGroup
    let entry: Block

    init() {
        pkg = b.CreatePackage("wire")
        intTy = b.context.GetInt64Ty()
        fn = b.CreateFunction(b.context.GetFuncTy(ArrayList<Type>(), intTy), "run", packageName: pkg.GetName())
        group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
    }

    func Number(block: Block, n: Int64): LocalVar {
        let c = b.CreateConstant(intTy, IntLiteral(n), block)
        block.AppendExpression(c)
        return c.GetResult().getOrThrow()
    }

    func RetSlot(): LocalVar {
        let a = b.CreateAllocate(b.context.GetRefTy(intTy), intTy, entry)
        entry.AppendExpression(a)
        let slot = a.GetResult().getOrThrow()
        fn.SetReturnValue(slot)
        return slot
    }

    func Return(block: Block, value: Value, ret: Value): Unit {
        block.AppendExpression(b.CreateStore(value, ret, block))
        block.AppendExpression(b.CreateExit(None, block))
    }

    func Decode(): ChirArenaWirePackage {
        return CHIRDeserializer.DeserializeArena(WireBytes(CHIRSerializer.Serialize(pkg)))
    }

    func Native(): ChirArenaWirePackage {
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let fns = pkg.GetGlobalFunctions()
        let defs = pkg.GetAllCustomTypeDef()
        let globals = pkg.GetGlobalVars()
        return ChirArenaWirePackage(pkg.GetName(), types,
            Array<ChirFuncArena>(fns.size, { i => ChirArenaImporter.ImportFunction(fns[i], types) }),
            globals: Array<GlobalId>(globals.size, { i => types.ImportGlobal(globals[i]) }),
            definitions: Array<DefId>(defs.size, { i => types.ImportDefinition(defs[i]) }))
    }

    func Back(decoded: ChirArenaWirePackage): Package {
        let b = CHIRBuilder(CHIRContext())
        let bytes = CHIRSerializer.Serialize(decoded)
        try {
            if (!CHIRDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size, b)) {
                throw IllegalStateException("legacy CR01 reader failed")
            }
        } finally { bytes.close() }
        return b.context.GetCurPackage().getOrThrow()
    }

    // Re-emit both reconstructed packages with the same legacy writer. Its
    // traversal assigns canonical wire IDs independent of arena allocation.
    func Differential(decoded: ChirArenaWirePackage): Package {
        let restored = Back(decoded)
        let input = CHIRSerializer.Serialize(pkg)
        let control = CHIRBuilder(CHIRContext())
        try {
            if (!CHIRDeserializer.Deserialize(input.GetBufferPointer(), input.size, control)) {
                throw IllegalStateException("legacy control decode failed")
            }
        } finally { input.close() }
        let expected = WireBytes(CHIRSerializer.Serialize(control.context.GetCurPackage().getOrThrow()))
        let actual = WireBytes(CHIRSerializer.Serialize(restored))
        @Expect(actual == expected, true)
        return restored
    }

    func Execution(): (Int64, Int64) {
        let sm = BasicSourceManager()
        let legacy = BCHIR()
        CHIR2BCHIR.CompilePackage(pkg, legacy, sm)
        let direct = BCHIR()
        let native = Native()
        CHIR2BCHIR.CompilePackage(native, direct, sm)
        return (Execute(legacy), Execute(direct))
    }

    private func Execute(code: BCHIR): Int64 {
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
        let cells = linked.GetLinkedByteCode()
        for (i in 0..cells.Size()) {
            if (cells.GetMangledNameAnnotation(i) == "run" && cells.Get(i) == OpCodeIndex(OpCode.FRAME)) {
                let result = BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: i)
                if (let ISuccess(value) <- result) { return value.GetInt() }
                throw IllegalStateException("interpreter failed")
            }
        }
        throw IllegalStateException("entry frame not linked")
    }
}

@Test
class ChirArenaWireBchirTest {
    @TestCase
    func LinearBodyRoundTrip(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        f.Return(f.entry, f.Number(f.entry, -27), ret)
        let decoded = f.Decode()
        let fn = f.Differential(decoded).GetGlobalFunctions()[0]
        let exprs = fn.GetEntryBlock().getOrThrow().GetExpressions()
        @Expect(exprs.size, 4)
        @Expect(exprs[0].GetExprKind(), ExprKind.ALLOCATE)
        @Expect(exprs[1].GetExprKind(), ExprKind.CONSTANT)
        @Expect(refEq(exprs[2].GetOperand(0), exprs[1].GetResult().getOrThrow()))
        @Expect(refEq(fn.GetReturnValue().getOrThrow(), exprs[0].GetResult().getOrThrow()))
    }

    @TestCase
    func ExceptionalSwitchWireRoundTrip(): Unit {
        let f = WireFixture()
        let callee = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "callee", packageName: "wire")
        let next = f.b.CreateBlock(f.group)
        let errorBlock = f.b.CreateBlock(f.group)
        let invokeBlock = f.b.CreateBlock(f.group)
        let exitBlock = f.b.CreateBlock(f.group)
        errorBlock.SetExceptions(ArrayList<ClassType>())
        let value = f.Number(f.entry, 42)
        let call = f.b.CreateTryApply(f.intTy, callee, FuncCallContext(), next, errorBlock, f.entry)
        f.entry.AppendExpression(call)
        next.AppendExpression(f.b.CreateMultiBranch(value, exitBlock, ArrayList<UInt64>([42, 43]),
            ArrayList<Block>([invokeBlock, invokeBlock]), next))
        let info = InvokeCallContext(callee, value, FuncCallContext(thisType: f.intTy), overflowStrategy: OverflowStrategy.WRAPPING)
        invokeBlock.AppendExpression(f.b.CreateTryInvoke(f.intTy, info, exitBlock, errorBlock, invokeBlock))
        errorBlock.AppendExpression(f.b.CreateExit(None, errorBlock))
        exitBlock.AppendExpression(f.b.CreateExit(None, exitBlock))
        let restored = f.Differential(f.Decode()).GetGlobalFunctions()[0]
        let blocks = restored.GetBody().getOrThrow().GetBlocks()
        let sw = (blocks[1].GetExpressions()[0] as MultiBranch).getOrThrow()
        @Expect(sw.GetCaseVals().toArray(), [42u64, 43u64])
        @Expect(refEq(sw.GetSuccessor(1), sw.GetSuccessor(2)))
        @Expect(refEq(sw.GetSuccessor(0), blocks[4]))
        @Expect(blocks[2].IsLandingPadBlock())
        @Expect(blocks[2].GetExceptions().size, 0)
        @Expect(refEq(blocks[0].GetExpressions()[1].GetSuccessor(1), blocks[2]))
        @Expect(refEq(blocks[3].GetExpressions()[0].GetSuccessor(1), blocks[2]))
    }

    @TestCase
    func NestedLambdaCapturesRoundTrip(): Unit {
        let f = WireFixture()
        let captured = f.Number(f.entry, 12)
        let sig = f.fn.GetFuncType().getOrThrow()
        let lambda = f.b.CreateLambda(sig, sig, f.entry, identifier: "nested")
        let group = f.b.CreateBlockGroup(f.fn)
        lambda.InitBody(group)
        let inner = f.b.CreateBlock(group)
        group.SetEntryBlock(inner)
        inner.AppendExpression(f.b.CreateDebug(f.b.context.GetUnitTy(), captured, "outer", inner))
        inner.AppendExpression(f.b.CreateExit(None, inner))
        f.entry.AppendExpression(lambda)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let decoded = f.Decode()
        let body = decoded.functions[0]
        @Expect(body.GroupCount(), 2u32)
        @Expect(body.GetCapturedVariables(1), [body.ReadExpr(0).result])
        let instr = f.Differential(decoded).GetGlobalFunctions()[0].GetEntryBlock().getOrThrow().GetExpressions()
        let nested = (instr[1] as Lambda).getOrThrow()
        @Expect(nested.GetIdentifier(), "nested")
        @Expect(refEq(nested.GetCapturedVariables()[0], instr[0].GetResult().getOrThrow()))
    }

    @TestCase
    func DebugAttributesAndPropertyLocation(): Unit {
        let f = WireFixture()
        let value = f.Number(f.entry, 1)
        let loc = DebugLocation("file.cj", 71, Position(7, 3), Position(9, 6), scopeInfo: ArrayList<Int64>([-4, 3]))
        let expr = value.GetExpr().getOrThrow()
        expr.EnableAttr(Attribute.PUBLIC)
        expr.SetNeedCheckArrayBound(false)
        expr.SetDebugLocation(loc)
        f.fn.SetPropLocation(loc)
        f.fn.SetCFFIWrapper(true)
        f.fn.SetFastNative(true)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let restored = f.Differential(f.Decode()).GetGlobalFunctions()[0]
        @Expect(restored.IsCFFIWrapper())
        @Expect(restored.IsFastNative())
        @Expect(restored.GetPropLocation() == loc)
        let c = restored.GetEntryBlock().getOrThrow().GetExpressions()[0]
        @Expect(c.TestAttr(Attribute.PUBLIC))
        @Expect(c.GetNeedCheckArrayBound(), false)
        @Expect(c.GetDebugLocation() == loc)
    }

    @TestCase
    func StructLayoutRoundTrip(): Unit {
        let f = WireFixture()
        let def = f.b.CreateStruct(INVALID_LOCATION, "Packed", "Packed", "wire", false)
        def.SetType(f.b.context.GetStructTy(def, ArrayList<Type>()))
        def.SetPacked(true)
        def.SetCStruct(true)
        def.SetAlignment(Some(32))
        def.AddInstanceVar(MemberVarInfo("x", f.intTy))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let restored = f.Differential(f.Decode()).GetAllStructDef()[0]
        @Expect(restored.IsPacked() && restored.IsCStruct())
        @Expect(restored.GetAlignment().getOrThrow(), 32)
        @Expect(restored.GetAllInstanceVars()[0].name, "x")
    }

    @TestCase
    func EnumFactoryArenaWireRoundTrip(): Unit {
        let f = WireFixture()
        let def = f.b.CreateEnum(INVALID_LOCATION, "Variant", "Variant", "wire", false, true)
        def.SetType(f.b.context.GetEnumTy(def, ArrayList<Type>()))
        def.AddCtor(EnumCtorInfo("Named", ArrayList<Type>(), mangledName: "_named",
            annoInfo: AnnoInfo("_factory", ArrayList<CustomAnnoInstance>([
                CustomAnnoInstance("Marker", ArrayList<String>(["one", "two"]), INVALID_LOCATION)
            ]))))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let native = f.Native()
        let read = ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(native)))
        let types = read.types
        let d = types.ReadDefinition(read.definitions[0])
        @Expect(d.isExhaustive, false)
        let ctor = types.DeclarationIdAt(d.constructors, 0)
        @Expect(types.ReadString(types.ReadEnumConstructor(ctor).mangledName), "_named")
        let annotation = read.EnumConstructorAnnoInfo(ctor)
        @Expect(annotation.GetAnnoFactoryFuncMangledName(), "_factory")
        @Expect(annotation.GetCustomAnnoInstances()[0].GetArgValues().toArray(), ["one", "two"])
        let again = ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(read)))
        @Expect(again.EnumConstructorAnnoInfo(ctor).GetCustomAnnoInstances()[0].GetAnnoClassName(), "Marker")
    }

    @TestCase
    func FileAndDistinctPackageRoots(): Unit {
        let f = WireFixture()
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let second = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "literal", packageName: "wire")
        f.pkg.SetPackageLiteralInitFunc(second)
        let path = "chir-arena-file-and-distinct-roots.cr01"
        try {
            CHIRSerializer.Serialize(f.Native(), path)
            let restored = f.Back(CHIRDeserializer.DeserializeArena(path))
            @Expect(restored.GetPackageInitFunc().getOrThrow().GetIdentifier(), "@run")
            @Expect(restored.GetPackageLiteralInitFunc().getOrThrow().GetIdentifier(), "@literal")
        } finally { FileUtil.Remove(path) }
    }

    @TestCase
    func IncorrectIdentifierRejected(): Unit {
        let f = WireFixture()
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(CHIRSerializer.Serialize(f.pkg))
        bytes[4] = 0
        @ExpectThrows[IllegalArgumentException](ChirArenaDeserializer.Deserialize(bytes))
    }

    @TestCase
    func InvalidRootOffsetRejected(): Unit {
        let f = WireFixture()
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(CHIRSerializer.Serialize(f.pkg))
        for (i in 0..4) { bytes[i] = 0xffu8 }
        @ExpectThrows[IllegalArgumentException](ChirArenaDeserializer.Deserialize(bytes))
    }

    @TestCase
    func ArithmeticExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let a = f.Number(f.entry, 12)
        let b = f.Number(f.entry, 7)
        let expr = f.b.CreateBinaryExpression(ExprKind.MUL, f.intTy, a, b, f.entry, overflowStrategy: OverflowStrategy.WRAPPING)
        f.entry.AppendExpression(expr)
        f.Return(f.entry, expr.GetResult().getOrThrow(), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 84)
        @Expect(direct, legacy)
    }

    @TestCase
    func BranchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let yes = f.b.CreateBlock(f.group)
        let no = f.b.CreateBlock(f.group)
        let predicate = f.b.CreateConstant(f.b.context.GetBoolTy(), BoolLiteral(false), f.entry)
        f.entry.AppendExpression(predicate)
        f.entry.AppendExpression(f.b.CreateBranch(predicate.GetResult().getOrThrow(), yes, no, f.entry))
        f.Return(yes, f.Number(yes, 9), ret)
        f.Return(no, f.Number(no, 37), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 37)
        @Expect(direct, legacy)
    }

    @TestCase
    func SwitchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let miss = f.b.CreateBlock(f.group)
        let hit = f.b.CreateBlock(f.group)
        let c = f.Number(f.entry, 17)
        f.entry.AppendExpression(f.b.CreateMultiBranch(c, miss, ArrayList<UInt64>([33, 17, 6]),
            ArrayList<Block>([miss, hit, hit]), f.entry))
        f.Return(miss, f.Number(miss, 7), ret)
        f.Return(hit, f.Number(hit, 31), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 31)
        @Expect(direct, legacy)
    }

    @TestCase
    func TupleFieldExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let first = f.Number(f.entry, 41)
        let second = f.Number(f.entry, 19)
        let pairTy = f.b.context.GetTupleTy(ArrayList<Type>([f.intTy, f.intTy]))
        let pair = f.b.CreateTuple(pairTy, ArrayList<Value>([first, second]), f.entry)
        let field = f.b.CreateField(f.intTy, pair.GetResult().getOrThrow(), ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpressions(ArrayList<Expression>([pair, field]))
        f.Return(f.entry, field.GetResult().getOrThrow(), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 19)
        @Expect(direct, legacy)
    }

    @TestCase
    func CallExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let callee = f.b.CreateFunction(f.b.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.intTy), "identity")
        let group = f.b.CreateBlockGroup(callee)
        callee.InitBody(group)
        let param = f.b.CreateParameter(f.intTy, INVALID_LOCATION, callee)
        let entry = f.b.CreateBlock(group)
        group.SetEntryBlock(entry)
        let alloc = f.b.CreateAllocate(f.b.context.GetRefTy(f.intTy), f.intTy, entry)
        entry.AppendExpression(alloc)
        callee.SetReturnValue(alloc.GetResult().getOrThrow())
        f.Return(entry, param, alloc.GetResult().getOrThrow())
        let arg = f.Number(f.entry, 53)
        let call = f.b.CreateApply(f.intTy, callee, FuncCallContext(args: ArrayList<Value>([arg])), f.entry)
        f.entry.AppendExpression(call)
        f.Return(f.entry, call.GetResult().getOrThrow(), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 53)
        @Expect(direct, legacy)
    }

    @TestCase
    func CatchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let handler = f.b.CreateBlock(f.group)
        handler.SetExceptions(ArrayList<ClassType>())
        let raised = f.Number(f.entry, 29)
        f.entry.AppendExpression(f.b.CreateRaiseException(raised, handler, f.entry))
        let caught = f.b.CreateGetException(f.intTy, handler)
        handler.AppendExpression(caught)
        f.Return(handler, caught.GetResult().getOrThrow(), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 29)
        @Expect(direct, legacy)
    }

    @TestCase
    func StructMemberExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let def = f.b.CreateStruct(INVALID_LOCATION, "Pair", "Pair", "wire", false)
        let ty = f.b.context.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("first", f.intTy))
        def.AddInstanceVar(MemberVarInfo("second", f.intTy))
        let alloc = f.b.CreateAllocate(f.b.context.GetRefTy(ty), ty, f.entry)
        f.entry.AppendExpression(alloc)
        let fieldRef = f.b.CreateGetElementRef(f.b.context.GetRefTy(f.intTy), alloc.GetResult().getOrThrow(),
            ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpression(fieldRef)
        let slot = fieldRef.GetResult().getOrThrow()
        f.entry.AppendExpression(f.b.CreateStore(f.Number(f.entry, 58), slot, f.entry))
        let load = f.b.CreateLoad(f.intTy, slot, f.entry)
        f.entry.AppendExpression(load)
        f.Return(f.entry, load.GetResult().getOrThrow(), ret)
        let (legacy, direct) = f.Execution()
        @Expect(legacy, 58)
        @Expect(direct, legacy)
    }


    @TestCase
    func ConstEvalInitializerExecutionParity(): Unit {
        let f = WireFixture()
        let global = f.b.CreateGlobalVar(f.b.context.GetRefTy(f.intTy), "answer", packageName: "wire")
        global.EnableAttr(Attribute.CONST)
        global.SetInitFunc(f.fn)
        f.fn.EnableAttr(Attribute.CONST)
        f.fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let c = f.Number(f.entry, 67)
        f.entry.AppendExpression(f.b.CreateStore(c, global, f.entry))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let sm = BasicSourceManager()
        let legacy = BCHIR()
        CHIR2BCHIR.CompilePackage(f.pkg, legacy, sm, initFuncsForConstVar: ArrayList<Function>([f.fn]), forConstEval: true)
        let native = f.Decode()
        let direct = BCHIR()
        CHIR2BCHIR.CompilePackage(native, direct, sm, initFuncsForConstVar: [native.initFunc], forConstEval: true)
        for (pkg in [legacy, direct]) {
            let linker = BCHIRLinker()
            let globals = linker.RunForConstEval(ArrayList<BCHIR>([pkg]))
            let interpreter = BCHIRInterpreter(linker.GetLinkedBCHIR(), BasicDiagnosticEngine())
            interpreter.SetGlobalVars(globals)
            let result = interpreter.Run(expectsReturn: false)
            @Expect(match (result) { case INotRun => true; case _ => false })
            @Expect(interpreter.PeekValueOfGlobal(linker.GetGVARId("answer")).GetInt(), 67)
        }
    }

}
