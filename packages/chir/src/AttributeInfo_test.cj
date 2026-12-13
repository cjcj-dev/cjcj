package cjcj::chir

import std.unittest.*
import std.unittest.testmacro.*

@Test
public class InlineCHIRAttributesTest {
    @TestCase
    public func highAndLowAttributesSurviveArenaSnapshots(): Unit {
        var attrs = AttributeInfoBits(0)
        attrs.Enable(Attribute.DOES_NOT_THROW)
        attrs.Enable(Attribute.FAST_NATIVE)
        let snapshot = AttributeInfo.FromWords(attrs.GetRawAttrs(), attrs.GetHiAttrs())
        var restored = AttributeInfoBits(0)
        restored.Append(snapshot.GetBits())
        snapshot.Disable(Attribute.FAST_NATIVE)
        attrs.Disable(Attribute.DOES_NOT_THROW)

        @Expect(attrs.Test(Attribute.FAST_NATIVE), true)
        @Expect(attrs.Test(Attribute.DOES_NOT_THROW), false)
        @Expect(restored.Test(Attribute.FAST_NATIVE), true)
        @Expect(restored.Test(Attribute.DOES_NOT_THROW), true)
        @Expect(restored.GetRawAttrs(), 1u64 << 38u64)
        let wire = CHIRSerializeAttributeInfo(AttributeInfo(restored))
        @Expect(wire, "38,71")
        let decoded = AttributeInfo()
        CHIRApplyAttributeInfo(decoded, wire)
        @Expect(decoded.Test(Attribute.FAST_NATIVE), true)
        @Expect(decoded.Test(Attribute.DOES_NOT_THROW), true)
    }
}
