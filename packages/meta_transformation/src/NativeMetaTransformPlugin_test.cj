package cjcj::meta_transformation

import cjcj::basic.CANGJIE_VERSION
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@C
func PluginValidationCallback(_: NativeMetaTransformPluginBuilderRef): Unit {}

@Test
class NativeMetaTransformPluginValidationTest {
    @TestCase
    func moveTransfersCallbacksAndLeavesSourceReusable(): Unit {
        let source = CHIRPluginManager()
        let first = MetaTransformConcept()
        let second = MetaTransformConcept()
        source.AddMetaTransform(first)
        let moved = CHIRPluginManager(source)
        source.AddMetaTransform(second)
        moved.MoveAssignFrom(moved)
        let visited = ArrayList<MetaTransformConcept>()
        moved.ForEachMetaTransformConcept({ item => visited.add(item) })
        @Assert(visited.size, 1)
        @Expect(refEq(visited[0], first))
        source.ForEachMetaTransformConcept({ item => visited.add(item) })
        @Assert(visited.size, 2)
        @Expect(refEq(visited[1], second))
    }

    @TestCase
    func nullVersionWithPresentCallbackIsRejected(): Unit {
        let callback: CFunc<(NativeMetaTransformPluginBuilderRef) -> Unit> = PluginValidationCallback
        let info = MetaTransformPluginInfo(CString(CPointer<UInt8>()), callback)
        @Expect(!IsValidNativePluginInfo(info))
    }

    @TestCase
    func matchingVersionStillRequiresCallback(): Unit {
        let callback = CFunc<(NativeMetaTransformPluginBuilderRef) -> Unit>(CPointer<Unit>())
        try (version = unsafe { LibC.mallocCString(CANGJIE_VERSION) }.asResource()) {
            @Expect(!IsValidNativePluginInfo(MetaTransformPluginInfo(version.value, callback)))
        }
    }

    @TestCase
    func versionValidationHasPositiveAndNegativeControls(): Unit {
        let callback: CFunc<(NativeMetaTransformPluginBuilderRef) -> Unit> = PluginValidationCallback
        try (version = unsafe { LibC.mallocCString(CANGJIE_VERSION) }.asResource()) {
            @Expect(IsValidNativePluginInfo(MetaTransformPluginInfo(version.value, callback)))
        }
        try (version = unsafe { LibC.mallocCString("incompatible-version") }.asResource()) {
            @Expect(!IsValidNativePluginInfo(MetaTransformPluginInfo(version.value, callback)))
        }
    }
}
