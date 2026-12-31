package cjcj::macro_pkg

import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset, FlatBufferString, Offset, Vector, VerifierOptions, VerifierTemplate}
import cjcj::lex.TokenKindFromIndex
import std.collection.*

// The SDK's LSPMacroServer dereferences a MacroMsgFormat FlatBuffer. Sending
// the self-hosted text format to that executable can crash it before dispatch.
private type WorkerVector = Vector<Offset<Any>>

func positionBytes(pos: Position): ArrayList<UInt8> {
    let bytes = ArrayList<UInt8>(12)
    appendPosition(bytes, pos.fileID, pos.line, pos.column)
    return bytes
}

private func workerPosition(pos: MacroMsgFormat_Position): Position {
    return Position(UInt64(pos.file_id()), Int64(pos.line()), Int64(pos.column()))
}

private func workerTokens(builder: FlatBufferBuilder, tokens: ArrayList<Token>): FlatBufferOffset {
    let values = ArrayList<FlatBufferOffset>()
    for (token in tokens) {
        values.add(CreateToken(builder, UInt8(TokenKindIndex(token.kind)), builder.CreateString(token.Value()),
            positionBytes(token.Begin()), positionBytes(token.End()), token.delimiterNum, singleQuote: token.isSingleQuote))
    }
    return builder.CreateVectorOffsets(values)
}

private func workerItems(builder: FlatBufferBuilder, items: ArrayList<ItemInfo>): FlatBufferOffset {
    let values = ArrayList<FlatBufferOffset>()
    for (item in items) {
        let value = match (item.kind) {
            case STRING => builder.CreateString(item.sValue)
            case INT => builder.CreateStructBytes(IntValue(item.iValue), 8)
            case BOOL => builder.CreateStructBytes(BoolValue(item.bValue), 1)
            case TKS => CreateTokensValue(builder, workerTokens(builder, item.tValue))
        }
        values.add(CreateItemInfo(builder, builder.CreateString(item.key), UInt8(ItemKindIndex(item.kind)), value))
    }
    return builder.CreateVectorOffsets(values)
}

private func workerCall(builder: FlatBufferBuilder, call: MacroCall): FlatBufferOffset {
    let inv = call.RequireInvocation()
    let id = CreateIdInfo(builder, builder.CreateString(call.GetIdentifier()), positionBytes(inv.macroCallDiagInfo.identifierPos))
    let children = ArrayList<ChildMessage>()
    CollectChildMessages(call, children)
    let messages = ArrayList<FlatBufferOffset>()
    for (child in children) {
        messages.add(CreateChildMsg(builder, builder.CreateString(child.childName), workerItems(builder, child.items)))
    }
    return CreateMacroCall(builder, id, inv.hasAttr, workerTokens(builder, inv.args), workerTokens(builder, inv.attrs),
        builder.CreateVectorOfStrings(call.parentNames), builder.CreateVectorOffsets(messages),
        builder.CreateString(call.methodName), builder.CreateString(call.packageName), builder.CreateString(call.libPath),
        positionBytes(call.GetBeginPos()), positionBytes(call.GetEndPos()), fullName: builder.CreateString(call.GetFullName()))
}

private func workerFrame(builder: FlatBufferBuilder, kind: UInt8, content: FlatBufferOffset): ArrayList<UInt8> {
    return ArrayList<UInt8>(FinishMacroMsgBuffer(builder, CreateMacroMsg(builder, kind, content)))
}

func workerCallsFrame(calls: ArrayList<MacroCall>): ArrayList<UInt8> {
    let builder = FlatBufferBuilder()
    let offsets = ArrayList<FlatBufferOffset>()
    for (call in calls) { offsets.add(workerCall(builder, call)) }
    return workerFrame(builder, MsgContent_multiCalls, CreateMultiMacroCalls(builder, builder.CreateVectorOffsets(offsets)))
}

func workerLibrariesFrame(paths: ArrayList<String>): ArrayList<UInt8> {
    let builder = FlatBufferBuilder()
    return workerFrame(builder, MsgContent_defLib, CreateDefLib(builder, builder.CreateVectorOfStrings(paths)))
}

func workerExitFrame(exitServer: Bool): ArrayList<UInt8> {
    let builder = FlatBufferBuilder()
    return workerFrame(builder, MsgContent_exitTask, builder.CreateStructBytes(ExitTask(exitServer), 1))
}

func isTextFrame(msg: ArrayList<UInt8>): Bool {
    return msg.size >= 5 && msg[0] == b'T' && msg[1] == b'Y' && msg[2] == b'P' && msg[3] == b'E' && msg[4] == b'|'
}

func checkedWorkerFrame(msg: ArrayList<UInt8>): MacroMsgFormat_MacroMsg {
    let bytes = msg.toArray()
    var options = VerifierOptions()
    options.maxTables = UInt32.Max
    if (!VerifyMacroMsgBuffer(bytes, VerifierTemplate(bytes, opts: options))) {
        throw IllegalArgumentException("invalid macro worker message")
    }
    return GetMacroMsg(bytes)
}

func readWorkerStrings(values: WorkerVector): ArrayList<String> {
    let result = ArrayList<String>()
    for (i in 0u32..values.size()) { result.add(FlatBufferString(values.data, values.GetOffset(i)).str()) }
    return result
}

private func readWorkerTokens(values: WorkerVector, tokens: ArrayList<Token>): Unit {
    tokens.clear()
    for (i in 0u32..values.size()) {
        let entry = MacroMsgFormat_Token(values.data, values.GetOffset(i))
        var token = Token(TokenKindFromIndex(UInt16(entry.kind())), entry.value().getOrThrow().str(),
            workerPosition(entry.begin().getOrThrow()), workerPosition(entry.end().getOrThrow()))
        token.delimiterNum = entry.delimiterNum()
        token.isSingleQuote = entry.GetField(14u16, false)
        tokens.add(token)
    }
}

private func readWorkerItems(values: WorkerVector, items: ArrayList<ItemInfo>): Unit {
    items.clear()
    for (i in 0u32..values.size()) {
        let entry = MacroMsgFormat_ItemInfo(values.data, values.GetOffset(i))
        let key = entry.key().getOrThrow().str()
        if (entry.value_type() == OptionValue_sValue) {
            items.add(ItemInfo(key, entry.value_as_sValue().getOrThrow().str()))
        } else if (entry.value_type() == OptionValue_iValue) {
            items.add(ItemInfo(key, entry.value_as_iValue().getOrThrow().val()))
        } else if (entry.value_type() == OptionValue_bValue) {
            items.add(ItemInfo(key, entry.value_as_bValue().getOrThrow().val()))
        } else if (entry.value_type() == OptionValue_tValue) {
            let tokens = ArrayList<Token>()
            readWorkerTokens(entry.value_as_tValue().getOrThrow().val().getOrThrow(), tokens)
            items.add(ItemInfo(key, tokens))
        } else {
            throw IllegalArgumentException("invalid macro item type")
        }
    }
}

func readWorkerCalls(values: WorkerVector): ArrayList<MacroCall> {
    let calls = ArrayList<MacroCall>()
    for (i in 0u32..values.size()) {
        let entry = MacroMsgFormat_MacroCall(values.data, values.GetOffset(i))
        let id = entry.id().getOrThrow()
        let decl = MacroExpandDecl()
        decl.begin = workerPosition(entry.begin().getOrThrow())
        decl.end = workerPosition(entry.end().getOrThrow())
        let inv = decl.invocation
        inv.atPos = decl.begin
        let info = inv.macroCallDiagInfo
        info.identifier = id.name().getOrThrow().str()
        info.identifierPos = workerPosition(id.pos().getOrThrow())
        info.fullName = if (let Some(p) <- entry.GetPointer(26u16)) {
            FlatBufferString(values.data, p).str()
        } else { info.identifier }
        decl.identifier = SrcIdentifier(info.identifier)
        inv.hasAttr = entry.hasAttrs()
        readWorkerTokens(entry.args().getOrThrow(), inv.args)
        readWorkerTokens(entry.attrs().getOrThrow(), inv.attrs)
        let call = MacroCall(decl)
        call.parentNames.add(all: readWorkerStrings(entry.parentNames().getOrThrow()))
        let children = entry.childMsges().getOrThrow()
        for (j in 0u32..children.size()) {
            let child = MacroMsgFormat_ChildMsg(values.data, children.GetOffset(j))
            let message = ChildMessage()
            message.childName = child.childName().getOrThrow().str()
            readWorkerItems(child.items().getOrThrow(), message.items)
            call.childMessages.add(message)
        }
        call.methodName = entry.methodName().getOrThrow().str()
        call.packageName = entry.packageName().getOrThrow().str()
        call.libPath = entry.libPath().getOrThrow().str()
        calls.add(call)
    }
    return calls
}

func installSdkResult(calls: ArrayList<MacroCall>, msg: ArrayList<UInt8>): Bool {
    let result = checkedWorkerFrame(msg).content_as_macroResult().getOrThrow()
    let id = result.id().getOrThrow()
    let name = id.name().getOrThrow().str()
    let pos = workerPosition(id.pos().getOrThrow())
    if (result.status() != 0 && result.status() != 2 && result.status() != 3 && result.status() != 4) { return false }
    for (call in calls) {
        let inv = call.RequireInvocation()
        if (!IsResultForMacCall(name, pos, inv)) { continue }
        if (call.isDataReady) { return false }
        // SDK results have no context-use flag. Never admit one to the cache.
        call.usedContext = true
        readWorkerTokens(result.tks().getOrThrow(), inv.newTokens)
        readWorkerItems(result.items().getOrThrow(), call.items)
        call.status = if (result.status() == 4) { MacroEvalStatus.FAIL } else { MacroEvalStatus.SUCCESS }
        let diags = result.diags().getOrThrow()
        for (i in 0u32..diags.size()) {
            let d = MacroMsgFormat_Diagnostic(diags.data, diags.GetOffset(i))
            call.DiagReport(Int64(d.diagSeverity()), MakeRange(workerPosition(d.begin().getOrThrow()),
                workerPosition(d.end().getOrThrow())), d.errorMessage().getOrThrow().str(), d.mainHint().getOrThrow().str())
        }
        for (parent in readWorkerStrings(result.assertParents().getOrThrow())) { call.ReportParentFailure(parent) }
        call.isDataReady = true
        return true
    }
    return false
}
