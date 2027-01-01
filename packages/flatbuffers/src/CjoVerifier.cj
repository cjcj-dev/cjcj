package cjcj::flatbuffers

// Wire layouts in ModuleFormatSchema.cj slot order. Each union occupies two
// slots (tag, payload). Table alternatives are in tag order starting at 1.
// The two recursive layouts use named cases to avoid cyclic initialization.
private enum CjoField {
    | Inline(Int64, Int64) // width, alignment
    | Text | Texts | Scalars(Int64)
    | Record(Array<CjoField>) | RequiredRecord(Array<CjoField>) | Records(Array<CjoField>)
    | TableUnion(Array<Array<CjoField>>)
    | Patterns | Constant | Constants
}

private let byteField = Inline(1, 1)
private let shortField = Inline(2, 2)
private let wordField = Inline(4, 4)
private let longField = Inline(8, 8)
private let positionField = Inline(20, 4)
private let indices = Scalars(4)
private let mode = [byteField]
private let fullId = [wordField, Text, wordField]
private let constraint = [positionField, positionField, wordField, indices, byteField]
private let genericInfo = [indices, Records(constraint)]
private let parameters = [indices, indices, wordField]
private let funcBody = [Records(parameters), wordField, wordField, byteField, byteField, Record(mode)]
private let arrayValue = [Scalars(1), Constants]
private let memberValue = [Text, wordField, byteField, Constant]
private let compositeValue = [wordField, Records(memberValue)]
private let autoDiff = [byteField, byteField, Text, Texts, Texts, longField]
private let pattern = [
    byteField, positionField, positionField, Patterns, indices, indices,
    Scalars(1), Constants, byteField, byteField, Records(mode)
]
private let declInfo = TableUnion([
    [indices, indices, Record(autoDiff), byteField, byteField, byteField, byteField], // Class
    [indices, indices], // Interface
    [indices, indices, Record(autoDiff)], // Struct
    [indices, indices, Record(autoDiff), byteField, byteField, positionField], // Enum
    [indices, indices], // Extend
    [byteField, byteField, indices, indices], // Prop
    [byteField, byteField, byteField, wordField, byteField, Constant, byteField], // Var
    [byteField, byteField, Record(pattern), wordField], // VarWithPattern
    [byteField, byteField, wordField], // Param
    [Record(funcBody), byteField, byteField, Record(autoDiff), byteField, byteField, byteField, byteField, byteField], // Func
    [byteField, indices], // BuiltIn
    [wordField] // Alias
])
private let annotation = [shortField, Text, Records([Text, wordField]), Record(fullId)]
private let pluginMetaEntry = [Text, Text]
private let decl = [
    shortField, byteField, Text, Record(fullId), Record(genericInfo), positionField, positionField,
    Text, positionField, Scalars(8), Records(annotation), wordField, Text, Text, Text, Inline(40, 8),
    byteField, declInfo, Records(fullId), Record(mode), byteField, Records(pluginMetaEntry)
]
private let exprInfo = TableUnion([
    [byteField, byteField], [byteField], [byteField, byteField], [byteField], // Call, Unary, Binary, IncOrDec
    [Text, byteField, byteField], // LitConst
    [Text, Record(fullId), indices, wordField, Record(mode), byteField], // Reference
    [RequiredRecord(funcBody), byteField], // Lambda
    [byteField, byteField], [Record(fullId), byteField], [byteField], // Assign, Array, Jump
    [byteField, byteField], [byteField], [byteField], // FuncArg, Subscript, Match
    [Scalars(1)], [Records(fullId), Patterns, Patterns, indices, indices], [Patterns], // Block, Try, LetPatternDestructor
    [Record(pattern), byteField], [Patterns], [Record(fullId)] // ForIn, MatchCase, Spawn
])
private let expr = [
    shortField, positionField, positionField, wordField, indices, wordField,
    byteField, byteField, exprInfo, Record(mode)
]
private let semaTyInfo = TableUnion([
    [wordField, byteField, byteField, Records(mode), Record(mode)], // FuncTy
    [Record(fullId), byteField], [Record(fullId), indices], [longField] // CompositeTy, GenericTy, ArrayTy
])
private let semaTy = [shortField, indices, byteField, semaTyInfo]
private let importSpec = [
    positionField, positionField, Texts, Text, Text, byteField, byteField, byteField, byteField,
    byteField, byteField, byteField, Text
]
private let featuresSet = [Records([Texts])]
private let fileInfo = [wordField, positionField, positionField, Record([Record(featuresSet)])]
private let cjoPackage = [
    Text, Inline(3, 1), Text, Text, Texts, Texts, Records([Records(importSpec)]), Records(semaTy),
    Records(decl), Records(expr), Records(compositeValue), byteField, byteField, Text,
    Records(fileInfo), Texts, Record([byteField, byteField]), Inline(16, 8)
]

private let MIN_CJO_MAX_TABLES: UInt32 = 1_000_000u32
private let MAX_CJO_MAX_TABLES: UInt32 = 64_000_000u32

public func VerifyCjoPackage(data: Array<UInt8>): Bool {
    var options = VerifierOptions()
    options.maxDepth = 128u32
    // Bound total visited tables proportionally to buffer length so large valid
    // .cjo files pass while small exponential shared-table DAG bombs are rejected.
    let scaledMaxTables = if (data.size <= 0) {
        MIN_CJO_MAX_TABLES
    } else if (data.size >= Int64(MAX_CJO_MAX_TABLES / 4u32)) {
        MAX_CJO_MAX_TABLES
    } else {
        let candidate = UInt32(data.size) * 4u32
        if (candidate < MIN_CJO_MAX_TABLES) { MIN_CJO_MAX_TABLES } else { candidate }
    }
    options.maxTables = scaledMaxTables
    return verifyCjoBuffer(data, options)
}

func verifyCjoBuffer(data: Array<UInt8>, options: VerifierOptions): Bool {
    if (data.size < 12 || data.size >= options.maxSize ||
        data[4] != b'C' || data[5] != b'J' || data[6] != b'O' || data[7] != b'F') {
        return false
    }
    let verifier = VerifierTemplate(data, opts: options)
    let reader = CjoVerifier(data, verifier, options.maxTables)
    return verifier.VerifyBuffer({root, _ => root >= 8 && reader.verifyTable(root, cjoPackage)})
}

private class CjoVerifier {
    private let data: Array<UInt8>
    private let verifier: VerifierTemplate
    private let maxStringVisits: UInt32
    private var stringVisits: UInt32 = 0u32

    init(data: Array<UInt8>, verifier: VerifierTemplate, maxStringVisits: UInt32) {
        this.data = data
        this.verifier = verifier
        this.maxStringVisits = maxStringVisits
    }

    private func verifyString(target: Int64): Bool {
        if (stringVisits >= maxStringVisits) { return false }
        stringVisits++
        return verifier.VerifyString(Some(target))
    }

    // All arithmetic widens 16/32-bit wire values to Int64. Only vtable
    // displacements are signed. Every child edge must advance in the buffer.
    func verifyTable(pos: Int64, fields: Array<CjoField>): Bool {
        let (vt, vtSize) = verifier.VerifyTableHeader(pos)
        if (vtSize < 4) { return false }
        // The entire even-sized vtable is in bounds, including the object size
        // and both bytes of every even slot below vtSize.
        let size = Int64(unsafe { data.ReadU16Unchecked(vt + 2) })
        if (size < 4 || !verifier.Verify(pos, size)) { return false }
        // Union tags always precede their payloads. Retain the checked
        // position of the tag (or tag vector), with zero for an absent slot.
        var previous: Int64 = 0
        for (i in 0..fields.size) {
            let slot = 4 + i * 2
            let offset = if (slot < vtSize) { Int64(unsafe { data.ReadU16Unchecked(vt + slot) }) } else { 0 }
            if (offset == 0) {
                if (let RequiredRecord(_) <- fields[i]) { return false }
                if (let Constants <- fields[i]) {
                    if (previous != 0) { return false }
                }
                previous = 0
                continue
            }
            if (offset < 4 || !verifyField(pos + offset, size - offset, fields[i], previous)) {
                return false
            }
            previous = pos + offset
        }
        return verifier.EndTable()
    }

    private func verifyField(pos: Int64, available: Int64, field: CjoField, previous: Int64): Bool {
        if (let Inline(width, alignment) <- field) {
            return width <= available && verifier.VerifyAlignment(pos, alignment)
        }
        if (available < 4) { return false }
        let offset = verifier.VerifyOffset(pos)
        if (offset == 0) { return false }
        let target = pos + offset
        match (field) {
            case Text => verifyString(target)
            case Scalars(width) => verifier.VerifyVectorOrString(target, width)
            case Record(layout) => verifyTable(target, layout)
            case RequiredRecord(layout) => verifyTable(target, layout)
            case TableUnion(layouts) =>
                let tag = if (previous == 0) { 0 } else { Int64(data[previous]) }
                // As in flatc, unknown alternatives are opaque to older readers.
                tag == 0 || tag > layouts.size || verifyTable(target, layouts[tag - 1])
            case Constant => previous == 0 || verifyConstant(target, data[previous])
            case Constants =>
                // The preceding field has already verified the byte vector.
                previous != 0 && verifyElements(target, field, previous + Int64(ReadScalar(data, previous, 0u32)))
            case Texts | Patterns => verifyElements(target, field, 0)
            case Records(_) => verifyElements(target, field, 0)
            case Inline(_, _) => false
        }
    }

    private func verifyElements(vec: Int64, field: CjoField, tags: Int64): Bool {
        if (!verifier.VerifyVectorOrString(vec, 4)) { return false }
        let count = ReadScalar(data, vec, 0u32)
        if (tags != 0 && ReadScalar(data, tags, 0u32) != count) { return false }
        for (i in 0..Int64(count)) {
            let pos = vec + 4 + i * 4
            let offset = verifier.VerifyOffset(pos)
            if (offset == 0) { return false }
            let target = pos + offset
            let valid = match (field) {
                case Texts => verifyString(target)
                case Records(layout) => verifyTable(target, layout)
                case Patterns => verifyTable(target, pattern)
                case Constants => verifyConstant(target, data[tags + 4 + i])
                case _ => false
            }
            if (!valid) { return false }
        }
        return true
    }

    private func verifyConstant(pos: Int64, tag: UInt8): Bool {
        match (tag) {
            case 1 | 2 => verifier.Verify<UInt8>(pos)
            case 3 | 4 => verifier.Verify<UInt16>(pos)
            case 5 | 6 | 9 | 13 => verifier.Verify<UInt32>(pos)
            case 7 | 8 | 10 => verifier.Verify<UInt64>(pos)
            case 11 => verifyTable(pos, arrayValue)
            case 12 => verifyString(pos)
            case _ => true
        }
    }
}
