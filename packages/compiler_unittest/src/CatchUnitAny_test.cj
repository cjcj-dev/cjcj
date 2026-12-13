package cjcj::compiler_unittest

import cjcj::chir.{ARENA_INVALID_ID, ARENA_LITERAL, ArenaExprKind, ArenaValueTag, ChirFuncArena, ChirTypeArena, ExprKind,
    LiteralKind, LiteralKindIndex}
import cjcj::frontend.CompileStage
import cjcj::option.CandidateEmitCHIRPhase
import std.unittest.*
import std.unittest.testmacro.*

// Inspect the real frontend's RAW CHIR, before lowering removes Unit values.
private func CountStoredUnitBoxes(body: ChirFuncArena): Int64 {
    var count: Int64 = 0
    let types = (body.Types() as ChirTypeArena).getOrThrow()
    for (expr in 0..body.ExprCount() where !body.IsDeleted(expr) && ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.STORE) {
        let box = body.ReadValue(body.Operand(expr, 0)).defExpr
        if (box == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(box).kind) != ExprKind.BOX) { continue }
        let constant = body.ReadValue(body.Operand(box, 0)).defExpr
        if (constant == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(constant).kind) != ExprKind.CONSTANT) {
            continue
        }
        let literal = body.Operand(constant, 0)
        if (ArenaValueTag(literal) == ARENA_LITERAL &&
            types.ReadConstant(body.ReadValue(literal).meta).kind == UInt8(LiteralKindIndex(LiteralKind.UNIT))) {
            count++
        }
    }
    return count
}

@Test
public class CatchUnitAnyTest {
    private func Check(body: String, expected: Int64): Unit {
        let source = "package catch_unit_any\npublic func probe(): Any {\n" +
            "let value: Any = try { throw Exception() } catch (_: Exception) { " + body +
            " }; return value\n}\n"
        let result = CompileSource(source, stage: CompileStage.MANGLING)
        @Assert(result.ok)
        result.instance.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
        @Assert(result.instance.PerformCHIRCompilation())
        @Expect(result.diag.GetErrorCount(), 0u64)
        var matched: Int64 = 0
        let data = result.instance.chirData.getOrThrow()
        let arena = data.GetCurrentArenaPackage().getOrThrow()
        let probe = arena.typeArena.strings.Lookup("probe").getOrThrow()
        for (id in 0..arena.FunctionCount()) {
            if (arena.typeArena.ReadFunction(id).sourceName == probe) {
                let body = arena.GetBody(id).getOrThrow()
                @Expect(CountStoredUnitBoxes(body), expected)
                matched++
            }
        }
        @Expect(matched, 1)
        println("CATCH_CHIR_ASSERT stored_unit_boxes=${expected}")
    }
    @TestCase public func explicitUnitWritesBoxedResult(): Unit { Check("()", 1) }
    @TestCase public func emptyBlockWritesBoxedResult(): Unit { Check("", 1) }
    @TestCase public func nonUnitCatchControl(): Unit { Check("43", 0) }
}
