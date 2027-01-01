package cjcj::flatbuffers

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

// Package at 24. fullPkgName and imports[0] share the string at 44.
private func sampleCjo(): Array<UInt8> {
    return [
        24, 0, 0, 0, b'C', b'J', b'O', b'F',
        14, 0, 12, 0, 0, 0, 0, 0, 4, 0, 0, 0, 8, 0, 0, 0,
        16, 0, 0, 0, 16, 0, 0, 0, 4, 0, 0, 0,
        1, 0, 0, 0, 4, 0, 0, 0,
        3, 0, 0, 0, b'p', b'k', b'g', 0
    ]
}

private func nestedCjo(depth: Int64): Array<UInt8> {
    let builder = FlatBufferBuilder()
    builder.StartTable(0)
    var pattern = builder.EndTable()
    for (_ in 1..depth) {
        let children = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([pattern]))
        builder.StartTable(4)
        builder.AddOffset(3, children)
        pattern = builder.EndTable()
    }
    let patterns = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([pattern]))
    builder.StartTable(1)
    builder.AddOffset(0, patterns)
    let info = builder.EndTable()
    builder.StartTable(9)
    builder.AddU8(7, 16u8) // ExprInfo.LetPatternDestructorInfo
    builder.AddOffset(8, info)
    let expr = builder.EndTable()
    let expressions = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([expr]))
    builder.StartTable(10)
    builder.AddOffset(9, expressions)
    builder.Finish(builder.EndTable(), "CJOF")
    return builder.GetBufferArray()
}

private func constantCjo(tags: Array<UInt8>): Array<UInt8> {
    let builder = FlatBufferBuilder()
    let text = builder.CreateString("abc")
    let types = builder.CreateVectorU8(ArrayList<UInt8>(tags))
    let values = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([text]))
    builder.StartTable(2)
    builder.AddOffset(0, types)
    builder.AddOffset(1, values)
    let array = builder.EndTable()
    builder.StartTable(4)
    builder.AddU8(2, 11u8) // MemberValue.value is an ArrayValue.
    builder.AddOffset(3, array)
    let member = builder.EndTable()
    let fields = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([member]))
    builder.StartTable(2)
    builder.AddOffset(1, fields)
    let composite = builder.EndTable()
    let composites = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([composite]))
    builder.StartTable(11)
    builder.AddOffset(10, composites)
    builder.Finish(builder.EndTable(), "CJOF")
    return builder.GetBufferArray()
}

@Test
class CjoVerifierTest {
    @TestCase
    func verifyStringTracksTerminatorAndRejectsTruncation(): Unit {
        let data: Array<UInt8> = [0, 0, 0, 0, 4, 0, 0, 0, b't', b'e', b's', b't', 0, 0, 0, 0]
        let verifier = VerifierTemplate(data, trackVerifierBufferSize: true)
        @Expect(verifier.VerifyString(None))
        @Expect(verifier.VerifyString(Some(4)))
        @Expect(verifier.GetComputedSize(), 16)
        @Expect(!VerifierTemplate(data[0..12]).VerifyString(Some(4)))
        data[12] = 1
        @Expect(!verifier.VerifyString(Some(4)))
        @Expect(verifier.GetComputedSize(), 0)
    }

    @TestCase
    func verifierMatchesFlatBuffersRangeBoundaries(): Unit {
        let verifier = VerifierTemplate(Array<UInt8>(16, repeat: 0u8))
        @Expect(!verifier.Verify(0, 16))
        @Expect(verifier.Verify(1, 15))
        @Expect(verifier.Verify(16, 0))
        @Expect(!verifier.Verify(1, 16))
        @Expect(!verifier.Verify(2, 15))
    }

    private func rejectChange(index: Int64, value: UInt8): Unit {
        let data = sampleCjo()
        data[index] = value
        @Expect(!VerifyCjoPackage(data))
    }

    @TestCase
    func sharedStringAndEveryTruncation(): Unit {
        let data = sampleCjo()
        @Expect(VerifyCjoPackage(data))
        for (length in 0..data.size) {
            @Expect(!VerifyCjoPackage(data[0..length]))
        }
    }

    @TestCase
    func identifierAndRoot(): Unit {
        rejectChange(4, b'X')
        rejectChange(0, 0)
        rejectChange(0, 25)
        rejectChange(0, 52)
        rejectChange(3, 128)
    }

    @TestCase
    func signedVtableAndObjectBounds(): Unit {
        rejectChange(24, 25)
        rejectChange(24, 15)
        rejectChange(27, 128)
        rejectChange(8, 2)
        rejectChange(8, 13)
        rejectChange(8, 64)
        rejectChange(10, 64)
        rejectChange(10, 11)
        rejectChange(16, 2)
        rejectChange(16, 5)
        rejectChange(16, 52)
    }

    @TestCase
    func vectorAndElementOffsets(): Unit {
        rejectChange(32, 0)
        rejectChange(32, 5)
        rejectChange(32, 20)
        rejectChange(36, 4)
        rejectChange(39, 255)
        rejectChange(40, 0)
        rejectChange(40, 5)
        rejectChange(40, 12)
        rejectChange(43, 255)
    }

    @TestCase
    func stringOffsetsLengthsAndTerminator(): Unit {
        rejectChange(28, 0)
        rejectChange(28, 15)
        rejectChange(31, 255)
        rejectChange(44, 4)
        rejectChange(47, 255)
        rejectChange(51, 1)
    }

    @TestCase
    func depthCountsPackageExpressionAndInfo(): Unit {
        // Repeated patterns share vtables, including forward vtable references.
        @Expect(VerifyCjoPackage(nestedCjo(125)))
        @Expect(!VerifyCjoPackage(nestedCjo(126)))
    }

    @TestCase
    func unionVectorsRequireMatchingTagsAndValidPayloads(): Unit {
        let data = constantCjo([12]) // ConstValue.StringValue
        @Expect(VerifyCjoPackage(data))
        data[data.size - 1] = 1
        @Expect(!VerifyCjoPackage(data))
        @Expect(!VerifyCjoPackage(constantCjo([])))
        @Expect(!VerifyCjoPackage(constantCjo([12, 12])))
        @Expect(!VerifyCjoPackage(constantCjo([11])))
    }

    @TestCase
    func requiredLambdaBodyAndInlineFieldWidths(): Unit {
        let builder = FlatBufferBuilder()
        builder.StartTable(0)
        let info = builder.EndTable()
        builder.StartTable(9)
        builder.AddU8(7, 7u8) // ExprInfo.LambdaInfo
        builder.AddOffset(8, info)
        let expr = builder.EndTable()
        let expressions = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([expr]))
        builder.StartTable(10)
        builder.AddOffset(9, expressions)
        builder.Finish(builder.EndTable(), "CJOF")
        @Expect(!VerifyCjoPackage(builder.GetBufferArray()))

        let data = sampleCjo()
        data[14] = 10 // CjoVersion needs three bytes, only two remain.
        @Expect(!VerifyCjoPackage(data))
    }

    @TestCase
    func tableAndSizeBudgets(): Unit {
        let data = nestedCjo(2)
        var limits = VerifierOptions()
        limits.maxTables = 5
        @Expect(verifyCjoBuffer(data, limits))
        limits.maxTables = 4
        @Expect(!verifyCjoBuffer(data, limits))
        limits.maxTables = 5
        limits.maxSize = data.size
        @Expect(!verifyCjoBuffer(data, limits))
    }

    @TestCase
    func amplifiedPatternDagRejectedByTableCap(): Unit {
        // 25 levels with fan-out 2 share the same child table, producing 2^26 - 1
        // logical table visits in under 1 KB while staying well within maxDepth=128.
        let builder = FlatBufferBuilder()
        builder.StartTable(0)
        var pattern = builder.EndTable()
        for (_ in 0..25) {
            let children = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([pattern, pattern]))
            builder.StartTable(4)
            builder.AddOffset(3, children)
            pattern = builder.EndTable()
        }
        let patterns = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([pattern]))
        builder.StartTable(1)
        builder.AddOffset(0, patterns)
        let info = builder.EndTable()
        builder.StartTable(9)
        builder.AddU8(7, 16u8) // ExprInfo.LetPatternDestructorInfo
        builder.AddOffset(8, info)
        let expr = builder.EndTable()
        let expressions = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([expr]))
        builder.StartTable(10)
        builder.AddOffset(9, expressions)
        builder.Finish(builder.EndTable(), "CJOF")
        @Expect(!VerifyCjoPackage(builder.GetBufferArray()))
    }

    @TestCase
    func extendedDeclFuncBinaryReferenceTrySlotsAreVerified(): Unit {
        // Build a valid package exercising Decl slots 20-21 (isRawIdentifier, pluginMeta),
        // FuncInfo slot 8 (runtimeAnnoBits), BinaryInfo slot 1 (hasSideEffect),
        // ReferenceInfo slot 5 (isRaw), and TryInfo slots 2-4 (handlers).
        let builder = FlatBufferBuilder()
        let key = builder.CreateString("k")
        let val = builder.CreateString("v")
        builder.StartTable(2)
        builder.AddOffset(0, key)
        builder.AddOffset(1, val)
        let metaEntry = builder.EndTable()
        let metaVec = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([metaEntry]))

        builder.StartTable(9)
        builder.AddU8(8, 0x05u8) // FuncInfo slot 8 runtimeAnnoBits
        let funcInfo = builder.EndTable()

        builder.StartTable(22)
        builder.AddU8(16, 10u8) // DeclInfo.FuncInfo
        builder.AddOffset(17, funcInfo)
        builder.AddU8(20, 1u8) // isRawIdentifier
        builder.AddOffset(21, metaVec) // pluginMeta
        let decl = builder.EndTable()
        let decls = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([decl]))

        builder.StartTable(2)
        builder.AddU8(1, 1u8) // BinaryInfo slot 1 hasSideEffect
        let binInfo = builder.EndTable()
        builder.StartTable(9)
        builder.AddU8(7, 3u8) // ExprInfo.BinaryInfo
        builder.AddOffset(8, binInfo)
        let binExpr = builder.EndTable()

        builder.StartTable(6)
        builder.AddU8(5, 1u8) // ReferenceInfo slot 5 isRaw
        let refInfo = builder.EndTable()
        builder.StartTable(9)
        builder.AddU8(7, 6u8) // ExprInfo.ReferenceInfo
        builder.AddOffset(8, refInfo)
        let refExpr = builder.EndTable()

        builder.StartTable(0)
        let pat = builder.EndTable()
        let hPats = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([pat]))
        let hBlks = builder.CreateVectorU32(ArrayList<UInt32>([1u32]))
        let hTys = builder.CreateVectorU32(ArrayList<UInt32>([1u32]))
        builder.StartTable(5)
        builder.AddOffset(2, hPats)
        builder.AddOffset(3, hBlks)
        builder.AddOffset(4, hTys)
        let tryInfo = builder.EndTable()
        builder.StartTable(9)
        builder.AddU8(7, 15u8) // ExprInfo.TryInfo
        builder.AddOffset(8, tryInfo)
        let tryExpr = builder.EndTable()

        let exprs = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([binExpr, refExpr, tryExpr]))
        builder.StartTable(10)
        builder.AddOffset(8, decls)
        builder.AddOffset(9, exprs)
        builder.Finish(builder.EndTable(), "CJOF")
        let valid = builder.GetBufferArray()
        @Expect(VerifyCjoPackage(valid))

        // Corrupting the NUL terminator of pluginMeta's value string must now be rejected.
        let badMeta = valid.clone()
        var found = false
        for (i in 0..(badMeta.size - 1)) {
            if (badMeta[i] == b'v' && badMeta[i + 1] == 0u8) {
                badMeta[i + 1] = b'!'
                found = true
                break
            }
        }
        @Assert(found)
        @Expect(!VerifyCjoPackage(badMeta))
    }

    @TestCase
    func amplifiedStringVectorRejectedByStringBudget(): Unit {
        let builder = FlatBufferBuilder()
        let s = builder.CreateString("x")
        let many = ArrayList<FlatBufferOffset>()
        for (_ in 0..10) { many.add(s) }
        let texts = builder.CreateVectorOffsets(many)
        builder.StartTable(5)
        builder.AddOffset(4, texts) // Package.imports ([string])
        builder.Finish(builder.EndTable(), "CJOF")
        let data = builder.GetBufferArray()

        var okOpts = VerifierOptions()
        okOpts.maxTables = 10u32
        @Expect(verifyCjoBuffer(data, okOpts))

        var tightOpts = VerifierOptions()
        tightOpts.maxTables = 9u32
        @Expect(!verifyCjoBuffer(data, tightOpts))
    }
}
