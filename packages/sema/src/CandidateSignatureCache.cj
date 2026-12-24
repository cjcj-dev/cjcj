package cjcj::sema

import std.collection.{ArrayList, HashMap}
import cjcj::ast.*

@OverflowWrapping
private func MixCandidateSigHash(seed: UInt64, value: Int64): UInt64 {
    return (seed ^ UInt64(value)) * 0x9E3779B97F4A7C15u64
}

@OverflowWrapping
private func MixCandidateSigHashU64(seed: UInt64, value: UInt64): UInt64 {
    return (seed ^ value) * 0x9E3779B97F4A7C15u64
}

private func FinishCandidateSigHash(h: UInt64): Int64 {
    return Int64(h & 0x7FFF_FFFF_FFFF_FFFFu64)
}

public struct CandidateFuncSigKey <: Hashable & Equatable<CandidateFuncSigKey> {
    public let fdId: Int64
    public let fdTyId: Int64
    // Inference can replace FuncTy.retTy without replacing the FuncTy.
    public let rawRetTyId: UInt64
    public let flags: UInt8
    public let paramCount: Int64
    private let cachedHash: Int64

    public init(fdId: Int64, fdTyId: Int64, rawRetTyId: UInt64, localModeEnabled: Bool,
        hasVariableLenArg: Bool, isC: Bool, paramCount: Int64) {
        this.fdId = fdId
        this.fdTyId = fdTyId
        this.rawRetTyId = rawRetTyId
        var f: UInt8 = 0u8
        if (localModeEnabled) { f |= 1u8 }
        if (hasVariableLenArg) { f |= 2u8 }
        if (isC) { f |= 4u8 }
        this.flags = f
        this.paramCount = paramCount
        var h = MixCandidateSigHash(0x517CC1B727220A95u64, fdId)
        h = MixCandidateSigHash(h, fdTyId)
        h = MixCandidateSigHashU64(h, rawRetTyId)
        h = MixCandidateSigHashU64(h, (UInt64(paramCount) << 8) | UInt64(f))
        this.cachedHash = FinishCandidateSigHash(h)
    }

    public func hashCode(): Int64 { return cachedHash }

    public operator func ==(other: CandidateFuncSigKey): Bool {
        return fdId == other.fdId && fdTyId == other.fdTyId && rawRetTyId == other.rawRetTyId &&
            flags == other.flags && paramCount == other.paramCount
    }

    public operator func !=(other: CandidateFuncSigKey): Bool { return !(this == other) }
}

internal func IsCacheableTy(ty: Ty): Bool {
    return Ty.IsTyCorrect(ty) && !ty.HasPlaceholder() && !ty.HasQuestTy()
}

private struct CandidateParam {
    let name: String
    let ty: Ty
    let isNamed: Bool
    let hasInitial: Bool
    let mode: ASTMode

    init(fd: FuncDecl, param: FuncParam, index: Int64) {
        name = param.identifier.Val()
        ty = param.GetTy().getOrThrow()
        isNamed = param.isNamedParam
        hasInitial = param.TestAttr(Attribute.HAS_INITIAL)
        mode = LocalParameterMode(fd, index)
    }
}

// Build the arrays and name index here so no caller retains mutable storage.
public class CandidateFuncSignature {
    internal let key: CandidateFuncSigKey
    private let params: Array<CandidateParam>
    private let paramCount: Int64
    private let tailHasInitialFrom: Array<Bool>
    public let positionalParamCount: Int64
    public let allPositional: Bool
    public let hasTrailingNamedParam: Bool
    public let lastNamedParamName: String
    public let receiverMode: ASTMode
    private let paramNameIndex: Option<HashMap<String, Int64>>
    public let fdTy: FuncTy
    public let fdHasGeneric: Bool
    public let isInGenericStructDecl: Bool
    public let isC: Bool
    public let hasVariableLenArg: Bool
    public let isConstructor: Bool
    public let isEnumConstructor: Bool
    public let isStatic: Bool
    public let isInstanceMember: Bool
    public let retIsClassThis: Bool
    public let nonThisRetTy: Option<Ty>
    public let retMode: ASTMode

    internal init(key: CandidateFuncSigKey, fd: FuncDecl, fdTy: FuncTy, source: ArrayList<FuncParam>,
        inGenericStruct: Bool, nonThisRetTy: Option<Ty>) {
        this.key = key
        let count = source.size
        let snapshot = Array<CandidateParam>(count, { i => CandidateParam(fd, source[i], i) })
        let tail = Array<Bool>(count + 1, repeat: true)
        var positional = count
        var i = count
        while (i > 0) {
            i--
            if (positional == i + 1 && snapshot[i].isNamed) { positional-- }
            tail[i] = tail[i + 1] && snapshot[i].hasInitial
        }
        params = snapshot
        paramCount = count
        tailHasInitialFrom = tail
        positionalParamCount = positional
        allPositional = positional == count
        hasTrailingNamedParam = positional < count
        lastNamedParamName = if (positional < count) { snapshot[count - 1].name } else { "" }
        paramNameIndex = if (count > 0) {
            let map = HashMap<String, Int64>(count)
            for (index in 0..count) {
                let name = snapshot[index].name
                if (!name.isEmpty() && !map.contains(name)) { map[name] = index }
            }
            Some(map)
        } else {
            None
        }
        receiverMode = GetReceiverMode(fd)
        this.fdTy = fdTy
        fdHasGeneric = fd.TestAttr(Attribute.GENERIC) || fdTy.HasGeneric()
        isInGenericStructDecl = inGenericStruct
        isC = fd.TestAttr(Attribute.C)
        hasVariableLenArg = fd.hasVariableLenArg
        isConstructor = fd.TestAttr(Attribute.CONSTRUCTOR)
        isEnumConstructor = fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)
        isStatic = fd.TestAttr(Attribute.STATIC)
        isInstanceMember = IsInstanceMember(fd)
        retIsClassThis = fdTy.retTy is ClassThisTy
        this.nonThisRetTy = nonThisRetTy
        retMode = fdTy.retMode
    }

    public func ParamCount(): Int64 { paramCount }
    public func ParamTy(i: Int64): Ty { params[i].ty }
    public func ParamIsNamed(i: Int64): Bool { params[i].isNamed }
    public func ParamHasInitial(i: Int64): Bool { params[i].hasInitial }
    public func TailHasInitialFrom(i: Int64): Bool { tailHasInitialFrom[i] }
    public func ParamMode(i: Int64): ASTMode {
        return if (i >= 0 && i < paramCount) { params[i].mode } else { ASTMode.NOT }
    }

    // Parameter syntax can change without replacing the interned FuncTy.
    internal func MatchesParam(fd: FuncDecl, index: Int64, param: FuncParam, ty: Ty): Bool {
        let saved = params[index]
        return saved.ty.objectId == ty.objectId && saved.isNamed == param.isNamedParam &&
            saved.hasInitial == param.TestAttr(Attribute.HAS_INITIAL) &&
            saved.name == param.identifier.Val() && saved.mode == LocalParameterMode(fd, index)
    }

    public func ArgName(arg: FuncArg): String {
        if (arg.TestAttr(Attribute.IMPLICIT_ADD)) {
            return lastNamedParamName
        }
        return if (arg.name.Empty()) { "" } else { arg.name.Val() }
    }

    public func FindParamIndex(name: String): Option<Int64> {
        if (let Some(map) <- paramNameIndex) {
            return map.get(name)
        }
        return None
    }

    public func HasSamePositionalArgs(callCtx: CallSiteSigContext): Bool {
        var posArgs = callCtx.positionalArgCount
        if (callCtx.hasImplicitLastArg && hasTrailingNamedParam && posArgs == callCtx.argCount) {
            posArgs--
        }
        return positionalParamCount == posArgs
    }

    // Returns a fresh ArrayList<Ty> matching TypeCheckUtil.GetParamTysInArgsOrder so callers
    // may freely mutate the returned list without affecting the cached parameter snapshot.
    public func CopyParamTysInArgsOrder(typeManager: TypeManager, ce: CallExpr,
        callCtx: CallSiteSigContext): ArrayList<Ty> {
        let argCount = callCtx.argCount
        if (callCtx.allPositionalArgs) {
            if (argCount == paramCount) {
                let out = ArrayList<Ty>(paramCount)
                for (i in 0..paramCount) { out.add(ParamTy(i)) }
                return out
            }
            if (argCount < paramCount) {
                if (!tailHasInitialFrom[argCount]) { return ArrayList<Ty>(0) }
                let out = ArrayList<Ty>(argCount)
                for (i in 0..argCount) { out.add(ParamTy(i)) }
                return out
            }
            if (isC) {
                let out = ArrayList<Ty>(argCount)
                for (i in 0..paramCount) { out.add(ParamTy(i)) }
                let ctypeTy = typeManager.GetCTypeTy()
                for (_ in paramCount..argCount) { out.add(ctypeTy) }
                return out
            }
            return ArrayList<Ty>(0)
        }

        var namedCoverage: Option<Array<Bool>> = None
        let out = ArrayList<Ty>(argCount)
        for (argIdx in 0..argCount) {
            let argName = ArgName(ce.args[argIdx])
            if (argName.isEmpty()) {
                if (namedCoverage.isSome()) { return ArrayList<Ty>(0) }
                if (argIdx < paramCount) {
                    out.add(ParamTy(argIdx))
                } else if (isC) {
                    out.add(typeManager.GetCTypeTy())
                } else {
                    return ArrayList<Ty>(0)
                }
            } else {
                let pIdx = FindParamIndex(argName) ?? return ArrayList<Ty>(0)
                let covered = if (let Some(existing) <- namedCoverage) {
                    existing
                } else {
                    let created = Array<Bool>(paramCount, { i => i < argIdx || ParamHasInitial(i) })
                    namedCoverage = Some(created)
                    created
                }
                out.add(ParamTy(pIdx))
                covered[pIdx] = true
            }
        }
        if (let Some(covered) <- namedCoverage) {
            for (hasTy in covered) {
                if (!hasTy) { return ArrayList<Ty>(0) }
            }
        } else if (argCount < paramCount && !tailHasInitialFrom[argCount]) {
            return ArrayList<Ty>(0)
        }
        return out
    }
}

// Argument shape is shared across overloads. Inference can update a member
// receiver in place, so read its current type for each candidate.
public class CallSiteSigContext {
    public let argCount: Int64
    public let positionalArgCount: Int64
    public let allPositionalArgs: Bool
    public let hasImplicitLastArg: Bool
    public let hasBaseFunc: Bool
    public let baseIsMemberAccess: Bool
    public let baseIsRefExpr: Bool
    public let isSuperCall: Bool
    public let hasSyntaxTypeArgs: Bool
    public let syntaxTypeArgIds: Array<Int64>
    public let syntaxTypeArgsCacheable: Bool
    internal let baseExpr: Option<Expr>
    public let hasCtx: Bool
    public let curStructSym: Option<Symbol>
    public let curStructSymId: Int64

    internal init(
        argCount: Int64,
        positionalArgCount: Int64,
        allPositionalArgs: Bool,
        hasImplicitLastArg: Bool,
        hasBaseFunc: Bool,
        baseIsMemberAccess: Bool,
        baseIsRefExpr: Bool,
        isSuperCall: Bool,
        hasSyntaxTypeArgs: Bool,
        syntaxTypeArgIds: Array<Int64>,
        syntaxTypeArgsCacheable: Bool,
        baseExpr: Option<Expr>,
        hasCtx: Bool,
        curStructSym: Option<Symbol>,
        curStructSymId: Int64
    ) {
        this.argCount = argCount
        this.positionalArgCount = positionalArgCount
        this.allPositionalArgs = allPositionalArgs
        this.hasImplicitLastArg = hasImplicitLastArg
        this.hasBaseFunc = hasBaseFunc
        this.baseIsMemberAccess = baseIsMemberAccess
        this.baseIsRefExpr = baseIsRefExpr
        this.isSuperCall = isSuperCall
        this.hasSyntaxTypeArgs = hasSyntaxTypeArgs
        this.syntaxTypeArgIds = syntaxTypeArgIds
        this.syntaxTypeArgsCacheable = syntaxTypeArgsCacheable
        this.baseExpr = baseExpr
        this.hasCtx = hasCtx
        this.curStructSym = curStructSym
        this.curStructSymId = curStructSymId
    }

    internal func EnclosingTy(): Option<Ty> {
        return curStructSym.flatMap({ sym => sym.node }).flatMap({ node => node.GetTy() })
    }

    public func IsContextCacheable(): Bool {
        if (!syntaxTypeArgsCacheable) { return false }
        if (let Some(expr) <- baseExpr) {
            if (!IsCacheableTy(expr.GetTy() ?? return false)) { return false }
        }
        if (curStructSym.isSome() && !IsCacheableTy(EnclosingTy() ?? return false)) { return false }
        return true
    }
}

public struct CandidateCallContextKey <: Hashable & Equatable<CandidateCallContextKey> {
    private let funcKey: CandidateFuncSigKey
    public let thisTyId: Int64
    public let enclosingStructSymId: Int64
    public let flags: UInt8
    private let syntaxTypeArgIds: Array<Int64>
    private let cachedHash: Int64

    public init(funcKey: CandidateFuncSigKey, thisTyId: Int64,
        enclosingStructSymId: Int64, flags: UInt8, syntaxTypeArgIds: Array<Int64>) {
        this.funcKey = funcKey
        this.thisTyId = thisTyId
        this.enclosingStructSymId = enclosingStructSymId
        this.flags = flags
        let ids = syntaxTypeArgIds.clone()
        this.syntaxTypeArgIds = ids
        var h = MixCandidateSigHash(0x9E3779B97F4A7C15u64, funcKey.hashCode())
        h = MixCandidateSigHash(h, thisTyId)
        h = MixCandidateSigHash(h, enclosingStructSymId)
        h = MixCandidateSigHashU64(h, UInt64(flags))
        for (argId in ids) {
            h = MixCandidateSigHash(h, argId)
        }
        this.cachedHash = FinishCandidateSigHash(h)
    }

    public func hashCode(): Int64 { return cachedHash }

    public operator func ==(other: CandidateCallContextKey): Bool {
        if (funcKey != other.funcKey ||
            thisTyId != other.thisTyId || enclosingStructSymId != other.enclosingStructSymId ||
            flags != other.flags || syntaxTypeArgIds.size != other.syntaxTypeArgIds.size) {
            return false
        }
        for (i in 0..syntaxTypeArgIds.size) {
            if (syntaxTypeArgIds[i] != other.syntaxTypeArgIds[i]) { return false }
        }
        return true
    }

    public operator func !=(other: CandidateCallContextKey): Bool { return !(this == other) }
}

// Immutable contextual candidate signature result safe for lock-free concurrent reads.
public class CandidateCallContextSig {
    public let isGenericCall: Bool
    public let callRetTy: Ty

    public init(isGenericCall: Bool, callRetTy: Ty) {
        this.isGenericCall = isGenericCall
        this.callRetTy = callRetTy
    }
}

public struct CandidateSigCacheStats {
    public let funcHits: Int64
    public let funcMisses: Int64
    public let callHits: Int64
    public let callMisses: Int64
    public let funcEntries: Int64
    public let callEntries: Int64

    public init(funcHits: Int64, funcMisses: Int64, callHits: Int64, callMisses: Int64,
        funcEntries: Int64, callEntries: Int64) {
        this.funcHits = funcHits
        this.funcMisses = funcMisses
        this.callHits = callHits
        this.callMisses = callMisses
        this.funcEntries = funcEntries
        this.callEntries = callEntries
    }
}

// Per-TypeManager candidate signature cache with lock-free read-only parent snapshots for parallel workers.
// During parallel body execution, parent maps are strictly immutable and read concurrently without locks,
// while each worker writes misses exclusively to its own private local maps.
public class CandidateSignatureCache {
    private let parentFuncSigs: Option<HashMap<CandidateFuncSigKey, CandidateFuncSignature>>
    private let parentCallSigs: Option<HashMap<CandidateCallContextKey, CandidateCallContextSig>>
    private var localFuncSigs: HashMap<CandidateFuncSigKey, CandidateFuncSignature> =
        HashMap<CandidateFuncSigKey, CandidateFuncSignature>()
    private var localCallSigs: HashMap<CandidateCallContextKey, CandidateCallContextSig> =
        HashMap<CandidateCallContextKey, CandidateCallContextSig>()
    private var funcHits: Int64 = 0
    private var funcMisses: Int64 = 0
    private var callHits: Int64 = 0
    private var callMisses: Int64 = 0

    public init() {
        parentFuncSigs = None
        parentCallSigs = None
    }

    private init(parentFunc: HashMap<CandidateFuncSigKey, CandidateFuncSignature>,
        parentCall: HashMap<CandidateCallContextKey, CandidateCallContextSig>) {
        parentFuncSigs = Some(parentFunc)
        parentCallSigs = Some(parentCall)
    }

    // Called at the coordinator barrier before parallel workers start. The parent maps are
    // frozen while workers run, so concurrent lookups across all workers are data-race free.
    public func ForkReadOnly(): CandidateSignatureCache {
        return CandidateSignatureCache(localFuncSigs, localCallSigs)
    }

    // Lock-free read-only lookup (does not mutate counters or maps; safe for direct concurrent calls).
    public func PeekFuncSig(key: CandidateFuncSigKey): Option<CandidateFuncSignature> {
        if (let Some(entry) <- localFuncSigs.get(key)) { return Some(entry) }
        if (let Some(parent) <- parentFuncSigs) { return parent.get(key) }
        return None
    }

    public func PeekCallSig(key: CandidateCallContextKey): Option<CandidateCallContextSig> {
        if (let Some(entry) <- localCallSigs.get(key)) { return Some(entry) }
        if (let Some(parent) <- parentCallSigs) { return parent.get(key) }
        return None
    }

    public func GetFuncSig(key: CandidateFuncSigKey): Option<CandidateFuncSignature> {
        if (let Some(entry) <- PeekFuncSig(key)) {
            funcHits++
            return Some(entry)
        }
        funcMisses++
        return None
    }

    public func PutFuncSig(key: CandidateFuncSigKey, value: CandidateFuncSignature): Unit {
        localFuncSigs[key] = value
    }

    public func GetCallSig(key: CandidateCallContextKey): Option<CandidateCallContextSig> {
        if (let Some(entry) <- PeekCallSig(key)) {
            callHits++
            return Some(entry)
        }
        callMisses++
        return None
    }

    public func PutCallSig(key: CandidateCallContextKey, value: CandidateCallContextSig): Unit {
        localCallSigs[key] = value
    }

    public func Size(): Int64 {
        return localFuncSigs.size + localCallSigs.size
    }

    public func Stats(): CandidateSigCacheStats {
        let pFunc = parentFuncSigs.map({ m => m.size }) ?? 0
        let pCall = parentCallSigs.map({ m => m.size }) ?? 0
        return CandidateSigCacheStats(funcHits, funcMisses, callHits, callMisses,
            localFuncSigs.size + pFunc, localCallSigs.size + pCall)
    }

    public func Clear(): Unit {
        localFuncSigs = HashMap<CandidateFuncSigKey, CandidateFuncSignature>()
        localCallSigs = HashMap<CandidateCallContextKey, CandidateCallContextSig>()
    }

    public func TrimIfLarge(limit: Int64): Unit {
        if (localFuncSigs.size + localCallSigs.size > limit) {
            Clear()
        }
    }
}
