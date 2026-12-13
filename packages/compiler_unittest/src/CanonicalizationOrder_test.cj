package cjcj::compiler_unittest

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::chir.{ArenaExprKind, CHIRBuilder, ExprKind}
import cjcj::chir.ChirArenaPackage as ChirPackage
import cjcj::frontend.CompileStage
import cjcj::meta_transformation.CHIRPluginManager
import cjcj::meta_transformation.MetaTransform
import cjcj::option.CandidateEmitCHIRPhase

class CanonicalizationOrderProbe <: MetaTransform<ChirPackage> {
    public var nameAccessAtPlugin: Int64 = 0
    public var ran: Bool = false

    public init() {
        super()
    }

    public func Run(decl: ChirPackage): Unit {
        ran = true
        nameAccessAtPlugin = CountNameAccess(decl)
        println("PLUGIN_SAW name_access=${nameAccessAtPlugin}")
    }
}

private func CountNameAccess(pkg: ChirPackage): Int64 {
    var count = 0i64
    for (id in 0..pkg.FunctionCount()) {
        let body = pkg.GetBody(id) ?? continue
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            if (kind == ExprKind.GET_ELEMENT_BY_NAME || kind == ExprKind.FIELD_BY_NAME) { count++ }
        }
    }
    return count
}

@Test
public class CanonicalizationOrderTest {
    @TestCase
    public func pluginSeesNameAccessBeforeCanonicalization(): Unit {
        let result = CompileSource("""
            package order_probe

            class Point {
                public var x: Int64 = 0
            }

            func readX(p: Point): Int64 {
                return p.x
            }
            """, stage: CompileStage.MANGLING)
        @Assert(result.ok)
        let probe = CanonicalizationOrderProbe()
        let instance = result.instance
        instance.invocation.globalOptions.emitCHIRPhase = CandidateEmitCHIRPhase.RAW
        instance.invocation.globalOptions.pluginPaths.add("order-probe")
        instance.metaTransformPluginBuilder.SetIsCppPlugin(true)
        instance.metaTransformPluginBuilder.RegisterCHIRPluginCallback({
            manager: CHIRPluginManager, _: CHIRBuilder => manager.AddMetaTransform(probe)
        })
        let chirOk = instance.PerformCHIRCompilation()
        @Assert(chirOk)
        @Assert(probe.ran)
        let arena = instance.chirData.getOrThrow().GetArenaPackage().getOrThrow()
        let finalCount = CountNameAccess(arena)
        var hasBody = false
        for (id in 0..arena.FunctionCount() where arena.HasBody(id)) {
            hasBody = true
            break
        }
        @Assert(hasBody)
        println("ORDER_ASSERT plugin_name_access=${probe.nameAccessAtPlugin} final_name_access=${finalCount}")
        @Assert(probe.nameAccessAtPlugin > 0)
        @Assert(finalCount == 0)
    }
}
