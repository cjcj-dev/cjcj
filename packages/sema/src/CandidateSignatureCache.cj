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
    public let flags: UInt8
    public let paramCount: Int64
    private let cachedHash: Int64

    public init(fdId: Int64, fdTyId: Int64, localModeEnabled: Bool, hasVariableLenArg: Bool,
        isC: Bool, paramCount: Int64) {
        this.fdId = fdId
        this.fdTyId = fdTyId
        var f: UInt8 = 0u8
        if (localModeEnabled) { f |= 1u8 }
        if (hasVariableLenArg) { f |= 2u8 }
        if (isC) { f |= 4u8 }
        this.flags = f
        this.paramCount = paramCount
        var h = MixCandidateSigHash(0x517CC1B727220A95u64, fdId)
        h = MixCandidateSigHash(h, fdTyId)
        h = MixCandidateSigHashU64(h, (UInt64(paramCount) << 8) | UInt64(f))
        this.cachedHash = FinishCandidateSigHash(h)
    }

    public func hashCode(): Int64 { return cachedHash }

    public operator func ==(other: CandidateFuncSigKey): Bool {
        return fdId == other.fdId && fdTyId == other.fdTyId &&
            flags == other.flags && paramCount == other.paramCount
    }

    public operator func !=(other: CandidateFuncSigKey): Bool { return !(this == other) }
}

// Immutable per-FuncDecl signature metadata cached once the declaration's parameter
// and function types are concrete. Safe for lock-free concurrent reads across workers.
public class CandidateFuncSignature {
    public let paramCount: Int64
    public let positionalParamCount: Int64
    public let allPositional: Bool
    public let hasTrailingNamedParam: Bool
    public let lastNamedParamName: String
    public let paramTys: Array<Ty>
    public let paramIsNamed: Array<Bool>
    public let paramHasInitial: Array<Bool>
    public let tailHasInitialFrom: Array<Bool>
    public let paramModes: Array<ASTMode>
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

    internal init(
        paramCount: Int64,
        positionalParamCount: Int64,
        hasTrailingNamedParam: Bool,
        lastNamedParamName: String,
        paramTys: Array<Ty>,
        paramIsNamed: Array<Bool>,
        paramHasInitial: Array<Bool>,
        tailHasInitialFrom: Array<Bool>,
        paramModes: Array<ASTMode>,
        receiverMode: ASTMode,
        paramNameIndex: Option<HashMap<String, Int64>>,
        fdTy: FuncTy,
        fdHasGeneric: Bool,
        isInGenericStructDecl: Bool,
        isC: Bool,
        hasVariableLenArg: Bool,
        isConstructor: Bool,
        isEnumConstructor: Bool,
        isStatic: Bool,
        isInstanceMember: Bool,
        retIsClassThis: Bool,
        nonThisRetTy: Option<Ty>,
        retMode: ASTMode
    ) {
        this.paramCount = paramCount
        this.positionalParamCount = positionalParamCount
        this.allPositional = positionalParamCount == paramCount
        this.hasTrailingNamedParam = hasTrailingNamedParam
        this.lastNamedParamName = lastNamedParamName
        this.paramTys = paramTys
        this.paramIsNamed = paramIsNamed
        this.paramHasInitial = paramHasInitial
        this.tailHasInitialFrom = tailHasInitialFrom
        this.paramModes = paramModes
        this.receiverMode = receiverMode
        this.paramNameIndex = paramNameIndex
        this.fdTy = fdTy
        this.fdHasGeneric = fdHasGeneric
        this.isInGenericStructDecl = isInGenericStructDecl
        this.isC = isC
        this.hasVariableLenArg = hasVariableLenArg
        this.isConstructor = isConstructor
        this.isEnumConstructor = isEnumConstructor
        this.isStatic = isStatic
        this.isInstanceMember = isInstanceMember
        this.retIsClassThis = retIsClassThis
        this.nonThisRetTy = nonThisRetTy
        this.retMode = retMode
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

    public func ParamModeAt(index: Int64): ASTMode {
        if (index >= 0 && index < paramModes.size) {
            return paramModes[index]
        }
        return ASTMode.NOT
    }

    public func HasSamePositionalArgs(callCtx: CallSiteSigContext): Bool {
        var posArgs = callCtx.positionalArgCount
        if (callCtx.hasImplicitLastArg && hasTrailingNamedParam && posArgs == callCtx.argCount) {
            posArgs--
        }
        return positionalParamCount == posArgs
    }

    // Returns a fresh ArrayList<Ty> matching TypeCheckUtil.GetParamTysInArgsOrder so callers
    // may freely mutate the returned list without affecting the cached immutable Array<Ty>.
    public func CopyParamTysInArgsOrder(typeManager: TypeManager, ce: CallExpr,
        callCtx: CallSiteSigContext): ArrayList<Ty> {
        let argCount = callCtx.argCount
        if (callCtx.allPositionalArgs) {
            if (argCount == paramCount) {
                let out = ArrayList<Ty>(paramCount)
                for (i in 0..paramCount) { out.add(paramTys[i]) }
                return out
            }
            if (argCount < paramCount) {
                if (!tailHasInitialFrom[argCount]) { return ArrayList<Ty>(0) }
                let out = ArrayList<Ty>(argCount)
                for (i in 0..argCount) { out.add(paramTys[i]) }
                return out
            }
            if (isC) {
                let out = ArrayList<Ty>(argCount)
                for (i in 0..paramCount) { out.add(paramTys[i]) }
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
                    out.add(paramTys[argIdx])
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
                    let created = Array<Bool>(paramCount, { i => i < argIdx || paramHasInitial[i] })
                    namedCoverage = Some(created)
                    created
                }
                out.add(paramTys[pIdx])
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

// Call-site-invariant context hoisted once per CallExpr across all overload candidates.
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
    public let hasBaseExpr: Bool
    public let baseExprTy: Option<Ty>
    public let baseExprTyId: Int64
    public let baseExprTyCacheable: Bool
    public let hasCtx: Bool
    public let curStructSym: Option<Symbol>
    public let curStructSymId: Int64
    public let curStructTy: Option<Ty>
    public let curStructTyId: Int64
    public let curStructTyCacheable: Bool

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
        hasBaseExpr: Bool,
        baseExprTy: Option<Ty>,
        baseExprTyId: Int64,
        baseExprTyCacheable: Bool,
        hasCtx: Bool,
        curStructSym: Option<Symbol>,
        curStructSymId: Int64,
        curStructTy: Option<Ty>,
        curStructTyId: Int64,
        curStructTyCacheable: Bool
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
        this.hasBaseExpr = hasBaseExpr
        this.baseExprTy = baseExprTy
        this.baseExprTyId = baseExprTyId
        this.baseExprTyCacheable = baseExprTyCacheable
        this.hasCtx = hasCtx
        this.curStructSym = curStructSym
        this.curStructSymId = curStructSymId
        this.curStructTy = curStructTy
        this.curStructTyId = curStructTyId
        this.curStructTyCacheable = curStructTyCacheable
    }

    public func IsContextCacheable(): Bool {
        return syntaxTypeArgsCacheable && baseExprTyCacheable && curStructTyCacheable
    }
}

// Contextual candidate signature cache key capturing the complete call-site semantic context:
// candidate decl + concrete FuncTy + localMode + receiver/thisTy + enclosing struct + syntax type args + call shape flags.
public struct CandidateCallContextKey <: Hashable & Equatable<CandidateCallContextKey> {
    public let fdId: Int64
    public let fdTyId: Int64
    public let localModeEnabled: Bool
    public let thisTyId: Int64
    public let enclosingStructSymId: Int64
    public let flags: UInt8
    public let syntaxTypeArgIds: Array<Int64>
    private let cachedHash: Int64

    public init(fdId: Int64, fdTyId: Int64, localModeEnabled: Bool, thisTyId: Int64,
        enclosingStructSymId: Int64, flags: UInt8, syntaxTypeArgIds: Array<Int64>) {
        this.fdId = fdId
        this.fdTyId = fdTyId
        this.localModeEnabled = localModeEnabled
        this.thisTyId = thisTyId
        this.enclosingStructSymId = enclosingStructSymId
        this.flags = flags
        this.syntaxTypeArgIds = syntaxTypeArgIds
        var h = MixCandidateSigHash(0x9E3779B97F4A7C15u64, fdId)
        h = MixCandidateSigHash(h, fdTyId)
        h = MixCandidateSigHash(h, thisTyId)
        h = MixCandidateSigHash(h, enclosingStructSymId)
        let modeBit: UInt64 = if (localModeEnabled) { 1u64 } else { 0u64 }
        h = MixCandidateSigHashU64(h, (UInt64(flags) << 1) | modeBit)
        for (argId in syntaxTypeArgIds) {
            h = MixCandidateSigHash(h, argId)
        }
        this.cachedHash = FinishCandidateSigHash(h)
    }

    public func hashCode(): Int64 { return cachedHash }

    public operator func ==(other: CandidateCallContextKey): Bool {
        if (fdId != other.fdId || fdTyId != other.fdTyId || localModeEnabled != other.localModeEnabled ||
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
    public let baseSig: CandidateFuncSignature
    public let isGenericCall: Bool
    public let callRetTy: Ty

    public init(baseSig: CandidateFuncSignature, isGenericCall: Bool, callRetTy: Ty) {
        this.baseSig = baseSig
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
