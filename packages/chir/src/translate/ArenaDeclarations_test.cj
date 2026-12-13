package cjcj::chir.translate

import cjcj::ast.{Attribute as AstAttribute, CallExpr, CallKind, ClassBody, ClassDecl, ClassTy, CreateRefExpr,
    FuncTy, Generic, GenericParamDecl, GenericsTy, SrcIdentifier}
import cjcj::chir.*
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaDeclarationsTest {
    @TestCase
    func importedParametersSurviveProjectionAndReflection(): Unit {
        let f = ArenaASTFixture()
        let driver = f.Lowerer()
        let arena = driver.BuildArenaPackage(f.ast)
        let types = arena.typeArena
        let ty = types.GetInt64Ty()
        let fn = driver.DeclareFunction(types.GetFuncTy([ty], types.GetUnitTy()), "external", imported: true)
        var row = types.ReadFunction(fn)
        row.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.ABSTRACT)
        types.SetFunction(fn, row)
        let loc = DebugLocation("api.cj", 7, Position(4, 2), Position(4, 9))
        driver.SetParameters(fn, [WireParameter(ty, types.InternString("%7"), types.InternString("amount"),
            types.EncodeFunctionLocation(loc), attrHigh: 1)])
        @Assert(!arena.HasBody(fn))
        let body = arena.ToWirePackage().functions[Int64(fn)]
        let param = body.ValueIdAt(0)
        let (name, source) = body.ValueNames(param)
        @Expect(types.ReadString(name), "%7")
        @Expect(types.ReadString(source), "amount")
        @Expect(body.DecodeLocation(body.ValueLocation(param)) == loc)
        @Expect(ArenaHasAttr(body.ValueAttributes(param), Attribute.READONLY))
        @Expect(body.ValueAttributes(param)[1], 1u64)
        @Expect(arena.FunctionParameters(fn)[0].sourceName, "amount")
    }

    @TestCase
    func outOfOrderDefaultsFollowWireParameterSlots(): Unit {
        let f = ArenaASTFixture()
        let driver = f.Lowerer()
        let arena = driver.BuildArenaPackage(f.ast)
        let types = arena.typeArena
        let ty = types.GetInt64Ty()
        let host = driver.DeclareFunction(types.GetFuncTy([ty, ty], types.GetUnitTy()), "host", imported: true)
        let helperSig = types.GetFuncTy([], ty)
        let first = driver.DeclareFunction(helperSig, "first")
        let second = driver.DeclareFunction(helperSig, "second")
        driver.SetParameters(host, [WireParameter(ty, types.InternString("%0"), types.InternString("a"), 0),
            WireParameter(ty, types.InternString("%1"), types.InternString("b"), 0)])
        LinkDefaultHelper(arena, host, 1, second)
        LinkDefaultHelper(arena, host, 0, first)
        let wire = arena.ToWirePackage().functions[Int64(host)]
        @Assert(wire.FunctionId(), host)
        for ((helper, index) in [(first, 0u32), (second, 2u32)]) {
            let param = wire.ValueIdAt(index)
            @Expect(ArenaValueTag(param), ARENA_PARAMETER)
            @Expect(wire.ParameterDefault(param), helper)
            @Expect(arena.wireMetadata.funcs[helper].hostFunc, host)
            @Expect(arena.wireMetadata.funcs[helper].hostParam, param)
        }
        @Expect(ParameterValue(arena, host, 3), (UInt32(ARENA_PARAMETER) << 29) | 5u32)
        try (bytes = ChirArenaSerializer.Serialize(arena.ToWirePackage())) {
            let restored = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
            @Expect(!restored.HasBody(host))
            let declaration = restored.ToWirePackage().functions[Int64(host)]
            for ((helper, index) in [(first, 0u32), (second, 2u32)]) {
                let param = declaration.ValueIdAt(index)
                @Expect(declaration.ParameterDefault(param), helper)
                @Expect(restored.wireMetadata.funcs[helper].hostParam, param)
            }
        }
    }

    @TestCase
    func importedInterfacesMergeWithIndexedExtensionsInOrder(): Unit {
        let f = ArenaASTFixture()
        let driver = f.Lowerer()
        let arena = driver.BuildArenaPackage(f.ast)
        let types = arena.typeArena
        let nominal = { isInterface: Bool =>
            var row = DefSlot()
            row.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))
            row.isInterface = isInterface
            row.attrBits = ArenaAttr(Attribute.IMPORTED)
            let id = types.ReserveDefinition(row)
            row.typeId = types.GetClassTy(id, [])
            types.SetDefinition(id, row)
            arena.definitions.add(id)
            id
        }
        let owner = nominal(false)
        let stored = types.ReadDefinition(nominal(true)).typeId
        let indexed = types.ReadDefinition(nominal(true)).typeId
        var row = types.ReadDefinition(owner)
        row.extendInterfaces = types.StoreDeclarationIds([stored])
        types.SetDefinition(owner, row)
        var ext = DefSlot()
        ext.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        ext.extendedType = row.typeId
        ext.parents = types.StoreDeclarationIds([indexed, indexed])
        arena.definitions.add(types.ReserveDefinition(ext))
        driver.SetExtendInfo()
        driver.SetExtendInfo()
        let merged = DeclarationIds(types, types.ReadDefinition(owner).extendInterfaces)
        @Assert(merged.size, 2)
        @Expect(merged[0], stored)
        @Expect(merged[1], indexed)
    }

    @TestCase
    func userNominalsCannotRegisterAsCoreTypes(): Unit {
        let f = ArenaASTFixture()
        for (name in ["Object", "Any"]) {
            let decl = ClassDecl()
            decl.identifier = SrcIdentifier(name)
            decl.body = ClassBody()
            decl.SetTy(ClassTy(name, decl, []))
            f.Publish(decl, name)
        }
        let types = f.Lowerer().BuildArenaPackage(f.ast).typeArena
        @Expect(types.GetObjectTy(), ARENA_INVALID_ID)
        @Expect(types.GetAnyTy(), ARENA_INVALID_ID)
    }

    @TestCase
    func inferredVariadicCallRetainsAnUnchangedTypeArgument(): Unit {
        let f = ArenaASTFixture()
        let driver = f.Lowerer()
        let arena = driver.BuildArenaPackage(f.ast)
        let generic = Generic()
        let binder = { name: String =>
            let decl = GenericParamDecl()
            decl.identifier = SrcIdentifier(name)
            decl.mangledName = "f." + name
            let ty = GenericsTy(name, decl)
            decl.SetTy(ty)
            generic.typeParameters.add(decl)
            ty
        }
        let t = binder("T")
        let u = binder("U")
        let a = f.Parameter("a", t)
        let fn = f.Add("f", [CreateRefExpr(a)], t, params: [a, f.Parameter("b", u)])
        fn.EnableAttr(AstAttribute.GENERIC)
        fn.funcBody.getOrThrow().generic = generic
        let call = (f.Call(fn, t, [CreateRefExpr(a), f.Integer(1)]) as CallExpr).getOrThrow()
        call.callKind = CallKind.CALL_VARIADIC_FUNCTION
        let base = call.baseFunc.getOrThrow()
        base.SetTy(FuncTy([t, f.intTy], t))
        let (trans, _, _) = TestInitializerTranslator(arena, driver.chirType, driver.globalCache, arena.initFunc)
        let inferred = trans.TranslateFuncInstArgs(call, fn)
        @Assert(inferred.size, 2)
        @Expect(inferred[0], trans.TranslateType(t))
        @Expect(inferred[1], trans.TranslateType(f.intTy))
        base.SetTy(fn.GetTy().getOrThrow())
        let unchanged = trans.TranslateFuncInstArgs(call, fn)
        @Assert(unchanged.size, 2)
        @Expect(unchanged[0], trans.TranslateType(t))
        @Expect(unchanged[1], trans.TranslateType(u))
    }
}
