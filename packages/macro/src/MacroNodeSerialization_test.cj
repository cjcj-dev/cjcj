package cjcj::macro_pkg

import std.unittest.*
import std.unittest.testmacro.*

@Test
class MacroNodeSerializationTest {
    private func encode(body: FuncBody): Array<UInt8> {
        let writer = NodeWriter(body)
        writer.builder.Finish(writer.SerializeFuncBody(body))
        return writer.builder.GetBufferArray()
    }

    @TestCase
    func missingParameterListEncodesLikeEmptyListWithoutMutatingBody(): Unit {
        let body = FuncBody()
        body.body = Block()
        let recovered = encode(body)
        @Expect(body.paramLists.isEmpty())
        body.paramLists.add(FuncParamList())
        @Expect(recovered, encode(body))
    }
}
