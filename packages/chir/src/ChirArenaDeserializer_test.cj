package cjcj::chir

import std.collection.*
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CommonChirArenaTest {
    private func WriteCommonPart(path: String, extra: Bool): Unit {
        let context = CHIRContext()
        let b = CHIRBuilder(context)
        let pkg = b.CreatePackage("common")
        let generic = context.GetGenericTy("common.T", "T")
        let ref = context.GetRefTy(generic)
        let sig = context.GetFuncTy(ArrayList<Type>([ref]), context.GetUnitTy())
        let record = b.CreateStructDef("common", "Record")
        record.SetType(context.GetStructTy(record, ArrayList<Type>()))
        record.AddInstanceVar(MemberVarInfo("member", context.GetInt64Ty()))
        pkg.AddStruct(record)
        b.CreateGlobalVar(context.GetRefTy(context.GetInt64Ty()), "state")
        let make = { name: String, callee: Option<Function> =>
            let fn = b.CreateFunction(sig, name, genericTypeParams: ArrayList<GenericType>([generic]))
            let group = b.CreateBlockGroup(fn)
            fn.InitBody(group)
            let block = b.CreateBlock(group)
            group.SetEntryBlock(block)
            let param = b.CreateParameter(ref, INVALID_LOCATION, fn)
            block.AppendExpression(b.CreateAllocate(ref, generic, block))
            if (let Some(shared) <- callee) {
                let call = FuncCallContext(args: ArrayList<Value>([param]), instTypeArgs: ArrayList<Type>([generic]))
                block.AppendExpression(b.CreateApply(context.GetUnitTy(), shared, call, block))
            }
            block.AppendExpression(b.CreateExit(None, block))
            fn
        }
        let first = make("shared", None)
        let initFn = if (extra) { make("second", Some(first)) } else { first }
        pkg.SetPackageInitFunc(initFn)
        pkg.SetPackageLiteralInitFunc(first)
        CHIRSerializer.Serialize(pkg, path, ToCHIRPhase.RAW)
    }

    @TestCase
    func mergesCommonFilesAndConvertsOnlySelectedMethods(): Unit {
        let dir = Directory.createTemp(".").toString()
        let paths = ArrayList<String>([dir + "/first.chir", dir + "/second.chir"])
        try {
            WriteCommonPart(paths[0], false)
            WriteCommonPart(paths[1], true)
            let pkg = ChirArenaDeserializer.LoadCommonChirArena(paths)
            let types = pkg.typeArena
            @Assert(pkg.FunctionCount(), 2u32)
            @Assert(pkg.definitions.size, 1)
            @Assert(pkg.globals.size, 1)
            let record = types.ReadDefinition(pkg.definitions[0])
            @Expect(ArenaHasAttr((record.attrBits, record.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let member = types.ReadMember(types.DeclarationIdAt(record.members, 0))
            @Expect(ArenaHasAttr((member.attrBits, member.attrHigh), Attribute.DESERIALIZED))
            let global = types.ReadGlobal(pkg.globals[0])
            @Expect(ArenaHasAttr((global.attrBits, global.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let first = pkg.literalInit
            let second = pkg.initFunc
            @Assert(first != second)
            @Expect(types.ReadString(types.ReadFunction(second).name), "@second")
            let row = types.ReadFunction(first)
            @Expect(ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let old = types.DeclarationIdAt(row.genericParams, 0)
            var replacement = types.ReadType(old)
            replacement.nameId = types.strings.Intern("specific.T")
            replacement.binderId = types.ReserveBinder()
            let specific = types.InternType(replacement, [])
            let mapping = HashMap<ChirTypeId, ChirTypeId>()
            mapping[old] = specific
            ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([second]), mapping)
            let updated = types.ReadFunction(second)
            @Expect(types.DeclarationIdAt(updated.genericParams, 0), specific)
            @Expect(types.TypeArgument(types.TypeArgument(updated.signature, 0), 0), specific)
            @Expect(types.ReadFunction(first).signature, row.signature)
            for (id in [first, second]) {
                let body = pkg.GetBody(id).getOrThrow()
                let ty = if (id == first) { old } else { specific }
                @Expect(body.WordAt(body.Payload(0), 0), UInt64(ty))
                @Expect(types.TypeArgument(body.ReadValue(body.ReadExpr(0).result).typeId, 0), ty)
                let param = ArenaOptParameters(body, body.ReadGroup(body.RootGroup()))[0]
                @Expect(types.TypeArgument(body.ReadValue(param).typeId, 0), ty)
            }
            let caller = pkg.GetBody(second).getOrThrow()
            let target = caller.ReadValue(caller.Operand(1, 0))
            @Expect(target.meta, first)
            @Expect(target.typeId, row.signature)
            let args = ArenaSpan.Unpack(caller.WordAt(caller.Payload(1), 0))
            @Expect(caller.IdAt(args, 0), specific)
            // IDs and both bodies must survive another independent serialization.
            let wire = ArenaPhase5BWirePackage(pkg)
            try (bytes = ChirArenaSerializer.Serialize(wire)) {
                let back = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
                @Expect(back.FunctionCount(), 2u32)
                @Expect(back.initFunc != back.literalInit)
            }
            paths.add(dir + "/missing.chir")
            let rejected = try {
                ChirArenaDeserializer.LoadCommonChirArena(paths)
                false
            } catch (_: IllegalArgumentException) { true }
            @Expect(rejected)
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }
}
