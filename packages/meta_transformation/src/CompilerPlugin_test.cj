package cjcj::meta_transformation

import std.unittest.*
import std.unittest.testmacro.*

private class OnlySema <: CompilerPlugin {
    public func describe(): PluginDescriptor {
        PluginDescriptor("sema", "1", PLUGIN_ABI_VERSION, -2, PLUGIN_STAGE_SEMA, incremental: false)
    }
    public func onSema(ctx: SemaPluginContext): Unit { ctx.emitNote("ok") }
}

@Test
class CompilerPluginTest {
    @TestCase
    func registrationIsScopedAndReentrant(): Unit {
        let token = [0i64]
        let plugin = PluginHostRegistry.load({ outer =>
            token[0] = outer
            let inner = PluginHostRegistry.load({ key => PluginHostRegistry.register(key, OnlySema()) })
            PluginHostRegistry.register(outer, inner) && !PluginHostRegistry.register(outer, OnlySema())
        })
        @Expect(plugin.describe().id, "sema")
        @Expect(plugin.describe().incremental, false)
        @Expect(PluginHostRegistry.register(token[0], OnlySema()), false)
        @ExpectThrows[IllegalArgumentException](PluginHostRegistry.load({ _ => true }))
        @ExpectThrows[IllegalArgumentException](PluginHostRegistry.load({ _ => false }))
    }
}
