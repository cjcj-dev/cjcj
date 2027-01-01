package cjcj::modules

import cjcj::ast.AttributeIndex
import cjcj::ast.Attribute as AstAttribute
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

func CollectCjoWireAttrBits(word: UInt64, base: Int64): Array<Int64> {
    let out = ArrayList<Int64>()
    ForEachCjoWireAttrBit(word, base, { idx: Int64 => out.add(idx) })
    return out.toArray()
}

// Reference: the original exhaustive 64-bit probe from ASTLoader GetAttributes.
func ProbeCjoWireAttrBits(word: UInt64, base: Int64): Array<Int64> {
    let out = ArrayList<Int64>()
    for (bit in 0..64) {
        if ((word & (1u64 << UInt64(bit))) != 0u64) {
            out.add(base + bit)
        }
    }
    return out.toArray()
}

@Test
class CjoWireAttrBitsTest {
    @TestCase
    func everyWireAttributeMapsBackToItsOwnOrdinal(): Unit {
        let loader = RoundTripLoader("wire.probe", CjoRoundTripServices())
        for (idx in 0..=AttributeIndex(AstAttribute.RECEIVER_INOUT)) {
            let attr = loader.FlatAttributeByIndex(idx)
            // AST_ATTR_END is a sentinel and ArkTS uses a separate annotation marker.
            if (idx == AttributeIndex(AstAttribute.AST_ATTR_END) || idx == AttributeIndex(AstAttribute.ARKTS)) {
                @Expect(attr.isNone(), true)
            } else {
                @Assert(attr.isSome(), true)
                @Expect(AttributeIndex(attr.getOrThrow()), idx)
            }
        }
        @Expect(loader.FlatAttributeByIndex(127).isNone(), true)
    }

    @TestCase
    func zeroWordVisitsNothing(): Unit {
        @Expect(CollectCjoWireAttrBits(0u64, 0).size, 0)
        @Expect(CollectCjoWireAttrBits(0u64, 64).size, 0)
    }

    @TestCase
    func sparseBitsAreAscendingAndOffsetByWord(): Unit {
        @Expect(CollectCjoWireAttrBits(0b1011u64, 0), [0, 1, 3])
        @Expect(CollectCjoWireAttrBits(0b1011u64, 64), [64, 65, 67])
        @Expect(CollectCjoWireAttrBits(1u64 << 63u64, 0), [63])
        @Expect(CollectCjoWireAttrBits(1u64 << 63u64, 64), [127])
    }

    @TestCase
    func matchesExhaustiveProbe(): Unit {
        let words: Array<UInt64> = [0u64, 1u64, 0x8000_0000_0000_0001u64, 0xFFFF_FFFF_FFFF_FFFFu64,
            0x0123_4567_89AB_CDEFu64, 0x5555_5555_5555_5555u64, 0xAAAA_AAAA_AAAA_AAAAu64, 1u64 << 40u64]
        for (word in words) {
            for (base in [0, 64, 128]) {
                @Expect(CollectCjoWireAttrBits(word, base), ProbeCjoWireAttrBits(word, base))
            }
        }
    }
}
