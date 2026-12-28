package cjcj::chir

// Source signatures stay in the CJO. Lower both definitions and external
// declarations, including the wire parameter sidecar used by legacy plugins.
extend ChirArenaPackage {
    public func AppendHiddenParameter(fn: FuncId, name: String, ty: ChirTypeId): Unit {
        var row = typeArena.ReadFunction(fn)
        let original = row.signature
        let sig = typeArena.ReadType(row.signature)
        ArenaRequire(sig.flags == 0 && sig.argLen > 0, "unsupported hidden parameter ABI")
        let n = sig.argLen - 1
        let args = Array<ChirTypeId>(Int64(n), { i => typeArena.TypeArgument(original, UInt32(i)) })
        let ret = typeArena.TypeArgument(original, n)
        row.signature = typeArena.GetFuncTy(args.concat([ty]), ret)
        typeArena.SetFunction(fn, row)
        let symbol = typeArena.InternString(name)
        if (let Some(params) <- wireMetadata.declarationParams.get(fn)) {
            wireMetadata.declarationParams[fn] = params.concat([WireParameter(ty, symbol, symbol, 0)])
        }
        if (let Some(body) <- GetBody(fn) && body.RootGroup() != ARENA_INVALID_ID) {
            let root = body.RootGroup()
            ArenaRequire(body.ReadGroup(root).paramLen == n, "parameter count mismatch")
            let param = body.CreateValue(ARENA_PARAMETER, ty, meta: n)
            body.SetValueMetadata(param, ty, ArenaAttr(Attribute.READONLY), 0, name: symbol, sourceName: symbol)
            body.AppendGroupParameter(root, param)
        }
    }
}
