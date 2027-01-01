// Exercise the linked serializer/deserializer, including MATCH_CASE metadata.
package unreachable_serialization

import cjcj::chir.*
import cjcj::chir.ser.*

// MatchCaseId's annotation union tag in the CR01 wire format.
const MATCH_CASE_TAG: UInt8 = 14u8

main(): Int64 {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "unreachable_serialization")
    var host = FuncSlot()
    host.name = types.InternString("@host")
    host.sourceName = types.InternString("host")
    host.packageName = types.InternString(pkg.name)
    host.signature = types.GetFuncTy([], types.GetUnitTy())
    host.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
    host.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
    host.defined = true
    let fn = types.AddFunction(host)
    types.SetPackageInitFuncIds(fn, fn)
    let body = ChirFuncArena(types, functionId: fn)
    let builder = ArenaBodyBuilder(body, types, ArenaLocalInternPool(types))
    let group = builder.CreateBlockGroup()
    body.SetRootGroup(group)
    let entry = builder.CreateBlock(group)
    body.SetGroupEntry(group, entry)
    let table = builder.CreateBlock(group)
    let end = builder.CreateBlock(group)
    let condition = builder.CreateBoolConstant(types.GetBoolTy(), true, entry)
    builder.CreateBranch(condition, table, end, entry, source: SourceExpr.MATCH_CASE)
    let selector = builder.CreateUIntConstant(types.GetUInt64Ty(), 1, table)
    builder.CreateMultiBranch(selector, end, [1], [end], table, source: SourceExpr.MATCH_CASE)
    body.SetValueAnnotations(body.ReadBlock(table).value, [ArenaAnnotationSlot(MATCH_CASE_TAG, 7)])
    builder.CreateExit(None, end)
    if (body.hasProvisionalIds) { body.PatchProvisionalIds(builder.pool.CommitTo(types)) }
    pkg.AddFunctionBody(fn, body)

    let file = "unreachable-serialization.chir"
    ChirArenaSerializer.Serialize(ArenaExportWirePackage(pkg), file)
    let restored = ChirArenaDeserializer.Deserialize(file)
    let loaded = restored.functions.size == 1
    println("SERIALIZATION_LOADED=${loaded}")
    if (!loaded) { return 1 }
    let result = restored.functions[0]
    let matches = { block: BlockId, kind: ExprKind =>
        let expr = result.ReadBlock(block).lastExpr
        Int64(result.ReadExpr(expr).kind) == ExprKindIndex(kind) &&
            result.WordAt(result.Payload(expr), 0) == UInt64(SourceExprIndex(SourceExpr.MATCH_CASE))
    }
    let branchOK = matches(entry, ExprKind.BRANCH)
    let tableOK = matches(table, ExprKind.MULTIBRANCH)
    let annotations = result.ValueAnnotations(result.ReadBlock(table).value)
    let caseOK = annotations.len == 1 && result.ReadAnnotation(annotations, 0).kind == MATCH_CASE_TAG &&
        result.ReadAnnotation(annotations, 0).bits == 7
    println("SERIALIZATION_BRANCH=${branchOK}")
    println("SERIALIZATION_MULTIBRANCH=${tableOK}")
    println("SERIALIZATION_CASE_ID=${caseOK}")
    return if (branchOK && tableOK && caseOK) { 0 } else { 1 }
}
