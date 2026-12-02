package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ChirArenaPrinterTest {
    @TestCase
    func printsRoundTrippedPackageInWireOrder(): Unit {
        let types = ChirTypeArena()
        let int64 = ArenaPrimitive(types, TypeKind.TYPE_INT64)
        let unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        var signature = TypeSlot()
        signature.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        var fn = FuncSlot()
        fn.name = types.strings.Intern("@run")
        fn.signature = types.InternType(signature, [unit])
        fn.defined = true
        let funcId = types.AddFunction(fn)

        var definition = DefSlot()
        definition.name = types.strings.Intern("@Record")
        let defId = types.ReserveDefinition(definition)
        var record = TypeSlot()
        record.kind = UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))
        record.defId = defId
        definition.typeId = types.InternType(record, [])
        types.SetDefinition(defId, definition)

        let number = ArenaScalarConstant(types, int64, LiteralKind.INT, 42)
        var global = GlobalSlot()
        global.name = types.strings.Intern("@answer")
        global.typeId = int64
        global.initializerKind = 1
        global.initializer = number
        let globalId = types.AddGlobal(global)

        let body = ChirFuncArena(types, functionId: funcId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        let done = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let result = body.CreateValue(ARENA_LOCAL, int64)
        body.SetValueMetadata(result, int64, 0, 0, name: types.strings.Intern("%answer"),
            sourceName: ARENA_INVALID_ID, loc: 0)
        let literal = body.CreateValue(ARENA_LITERAL, int64, meta: number)
        body.AppendExpr(entry, ExprKind.CONSTANT, [literal], result: result)
        body.AppendExpr(entry, ExprKind.GOTO, [body.ReadBlock(done).value])
        body.AppendExpr(done, ExprKind.EXIT, [])

        let pkg = ChirArenaWirePackage("printer_fixture", types, [body], definitions: [defId], globals: [globalId],
            access: UInt8(AccessLevelIndex(AccessLevel.PUBLIC)), phase: ToCHIRPhaseIndex(ToCHIRPhase.OPT))
        let expected = String.join([
            "ToCHIRPhase: opt",
            "package: printer_fixture",
            "packageAccessLevel: public",
            "struct @Record",
            "global @answer: Int64 = 42",
            "func @run: () -> Unit {",
            "  group ^g0() entry ^bb0",
            "  block ^bb0:",
            "    %answer: Int64 = Constant 42",
            "    GoTo -> ^bb1",
            "  block ^bb1:",
            "    Exit",
            "}",
            ""
        ], delimiter: "\n")
        try (buffer = ChirArenaSerializer.Serialize(pkg)) {
            let wire = ChirArenaDeserializer.Deserialize(buffer.GetBufferPointer(), buffer.size)
            @Expect(ChirArenaPrinter.PrintPackage(wire), expected)
            try (again = ChirArenaSerializer.Serialize(wire)) {
                let decoded = ChirArenaDeserializer.Deserialize(again.GetBufferPointer(), again.size)
                @Expect(ChirArenaPrinter.PrintPackage(decoded), expected)
            }
        }
    }
}
