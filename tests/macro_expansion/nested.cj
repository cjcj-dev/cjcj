package sample
import std.unittest.*
import std.unittest.testmacro.*
@Test
public class Group {
    @TestCase
    public func example(): Unit {
        let x = Array<Byte>(3, {_ => 1u8}) @ local!
        @Assert(x.size, 3)
    }
}
