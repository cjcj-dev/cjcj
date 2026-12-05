package cjcj::sema.GenericInstantiation

import std.collection.HashMap
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::option.{GlobalOptions, OptimizationLevel, OutputMode, enumIndex}
import cjcj::sema.*

private var currentPolicy = InstantiationPolicy()

public func SetOptLevel(opts: GlobalOptions): Unit {
    currentPolicy = InstantiationPolicy(opts)
}

internal func ResetInstantiationPolicyCache(): Unit {
    currentPolicy.ClearCache()
}

public func GetOptLevel(): OptimizationLevel { return currentPolicy.optimizationLevel }

public func RequireInstantiation(decl: Decl, eager!: Bool = false): Bool {
    return currentPolicy.RequireInstantiation(decl, eager: eager)
}

func IsDeferredLocalFrozenMember(decl: Decl): Bool {
    return currentPolicy.IsDeferredLocalFrozenMember(decl)
}

func CurrentInstantiationPolicy(): InstantiationPolicy { return currentPolicy }

private func IsCPointerFrozenMember(decl: Decl): Bool {
    if (decl.fullPackageName != "std.core" || decl.astKind != ASTKind.FUNC_DECL ||
        !decl.HasAnno(AstAnnotationKind.FROZEN)) {
        return false
    }
    if (let Some(outer) <- decl.outerDecl) {
        if (let Some(extendDecl) <- (outer as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    return extendedTy.IsPointer()
                }
            }
        }
    }
    return false
}

// One compilation's reachability rules, shared by the worklist and clone paths.
public struct InstantiationPolicy {
    let optimizationLevel: OptimizationLevel
    private let outputMode: OutputMode
    private let enableLocalMode: Bool
    // Per-policy memoization keyed by Decl.objectId:
    // bit 0/1 = cached/value for eager=false, bit 2/3 = cached/value for eager=true.
    private let cache: HashMap<Int64, UInt8>

    public init() {
        optimizationLevel = OptimizationLevel.O0
        outputMode = OutputMode.EXECUTABLE
        enableLocalMode = false
        cache = HashMap<Int64, UInt8>()
    }

    public init(opts: GlobalOptions) {
        optimizationLevel = opts.optimizationLevel
        outputMode = opts.outputMode
        enableLocalMode = opts.enableLocalMode
        cache = HashMap<Int64, UInt8>()
    }

    private init(optimizationLevel: OptimizationLevel, outputMode: OutputMode, enableLocalMode: Bool) {
        this.optimizationLevel = optimizationLevel
        this.outputMode = outputMode
        this.enableLocalMode = enableLocalMode
        this.cache = HashMap<Int64, UInt8>()
    }

    // Create a thread-local copy with an independent cache for parallel workers.
    internal func Fork(): InstantiationPolicy {
        return InstantiationPolicy(optimizationLevel, outputMode, enableLocalMode)
    }

    internal func ClearCache(): Unit {
        cache.clear()
    }

    // A non-local compilation does not need unreferenced local-mode overloads.
    public func IsDeferredLocalFrozenMember(decl: Decl): Bool {
        if (enableLocalMode || !decl.IsFuncOrProp() || !decl.HasAnno(AstAnnotationKind.FROZEN) ||
            !IsInDeclWithAttribute(decl, Attribute.IMPORTED)) {
            return false
        }
        if (HasModalInputs(decl) || HasLocalModifier(decl, TokenKind.EXCLAVE)) {
            return true
        }
        if (let Some(ty) <- decl.GetTy()) {
            return HasLocalSignature(ty)
        }
        return false
    }

    public func RequireInstantiation(decl: Decl, eager!: Bool = false): Bool {
        if (outputMode == OutputMode.CHIR) {
            return false
        }
        let key = decl.objectId
        let computedBit: UInt8 = if (eager) { 4u8 } else { 1u8 }
        let valueBit: UInt8 = if (eager) { 8u8 } else { 2u8 }
        if (let Some(bits) <- cache.get(key)) {
            if ((bits & computedBit) != 0u8) {
                return (bits & valueBit) != 0u8
            }
        }
        let result = computeRequireInstantiation(decl, eager)
        let prev = cache.get(key) ?? 0u8
        let next = if (result) { prev | computedBit | valueBit } else { (prev | computedBit) & (!valueBit) }
        cache[key] = next
        return result
    }

    private func computeRequireInstantiation(decl: Decl, eager: Bool): Bool {
        if (decl.IsCommonMatchedWithSpecific()) {
            return false
        }
        if (eager && IsDeferredLocalFrozenMember(decl)) {
            return false
        }
        if (IsCPointerFrozenMember(decl)) {
            return true
        }
        if (decl.astKind == ASTKind.INTERFACE_DECL) {
            return false
        }
        if (decl.IsNominalDecl()) {
            if (enumIndex(optimizationLevel) >= enumIndex(OptimizationLevel.O2) && !decl.TestAttr(Attribute.IMPORTED)) {
                return true
            }
            if (decl.TestAttr(Attribute.GENERIC)) {
                for (member in decl.GetMemberDecls()) {
                    if (RequireInstantiation(member, eager: eager)) {
                        return true
                    }
                }
            }
            return false
        }
        if (IsVirtualMember(decl)) {
            return false
        }
        if (decl.IsConst()) {
            return true
        }
        if (decl.TestAttr(Attribute.CONTAINS_MOCK_CREATION_CALL) && decl.HasAnno(AstAnnotationKind.FROZEN)) {
            return true
        }
        if (enumIndex(optimizationLevel) < enumIndex(OptimizationLevel.O2)) {
            return false
        }
        if (!IsInDeclWithAttribute(decl, Attribute.IMPORTED)) {
            return true
        }
        return decl.HasAnno(AstAnnotationKind.FROZEN)
    }
}
