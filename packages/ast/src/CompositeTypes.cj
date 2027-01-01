package cjcj::ast

import std.collection.*

private func boolHash(value: Bool): Int64 {
    return if (value) { 1 } else { 0 }
}

public class ArrayTy <: Ty {
    public var dims: UInt64 = 0

    public init(elemTy: Ty, dims: UInt64) {
        super(TypeKind.TYPE_ARRAY, argCapacity: 1)
        name = "RawArray"
        this.dims = dims
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        var out = typeArgs[0].String()
        for (_ in 0..dims) {
            out = "Array<" + out + ">"
        }
        return out
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, typeArgs[0].objectId.hashCode())
        }
        out = hashCombine(out, Int64(dims))
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_ARRAY))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightArray) <- (right as ArrayTy)) {
            if (dims != rightArray.dims || typeArgs.size != rightArray.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightArray.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class VArrayTy <: Ty {
    public var size: Int64 = 0

    public init(elemTy: Ty, size: Int64) {
        super(TypeKind.TYPE_VARRAY, argCapacity: 1)
        name = "VArray"
        this.size = size
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        return "VArray<${typeArgs[0].String()}, $${size}>"
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, typeArgs[0].objectId.hashCode())
        }
        out = hashCombine(out, size)
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_VARRAY))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightVArray) <- (right as VArrayTy)) {
            if (size != rightVArray.size || typeArgs.size != rightVArray.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightVArray.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class PointerTy <: Ty {
    public init(elemTy: Ty) {
        super(TypeKind.TYPE_POINTER, argCapacity: 1)
        name = "CPointer"
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        return "CPointer<${typeArgs[0].String()}>"
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, typeArgs[0].objectId.hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_POINTER))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightPointer) <- (right as PointerTy)) {
            if (typeArgs.size != rightPointer.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightPointer.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class CStringTy <: Ty {
    public init() {
        super(TypeKind.TYPE_CSTRING)
        name = "CString"
    }

    public override func String(): String {
        return "CString"
    }
}

public class TupleTy <: Ty {
    public var isClosureTy: Bool = false

    public init(elemTys: Array<Ty>, isClosureTy!: Bool = false) {
        super(TypeKind.TYPE_TUPLE, args: elemTys)
        name = "Tuple"
        this.isClosureTy = isClosureTy
    }

    public override func String(): String {
        let prefix = if (isClosureTy) { "Closure<" } else { "Tuple<" }
        return prefix + Ty.GetTypesToStr(typeArgs, ", ") + ">"
    }

    public override func Hash(): Int64 {
        var out = hashCombine(0, boolHash(isClosureTy))
        for (typeArg in typeArgs) {
            out = hashCombine(out, typeArg.objectId.hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_TUPLE))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightTuple) <- (right as TupleTy)) {
            if (isClosureTy != rightTuple.isClosureTy || typeArgs.size != rightTuple.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightTuple.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

// Locality belongs to a signature slot, never to the shared primitive Ty.
public class FuncTyConfig {
    public var paramModes: Array<ASTMode> = []
    public var retMode: ASTMode = ASTMode.NOT

    public func ReadModes(ft: FuncType): Unit {
        for (param in ft.paramTypes) {
            if (TypeMode(param) != ASTMode.NOT) {
                paramModes = Array<ASTMode>(ft.paramTypes.size, { i => TypeMode(ft.paramTypes[i]) })
                break
            }
        }
        retMode = TypeMode(ft.retType)
    }

    public func ReadModes(fb: FuncBody): Unit {
        if (!fb.paramLists.isEmpty()) {
            let params = fb.paramLists[0].params
            for (param in params) {
                if (TypeMode(param.typeNode) != ASTMode.NOT) {
                    paramModes = Array<ASTMode>(params.size, { i => TypeMode(params[i].typeNode) })
                    break
                }
            }
        }
        retMode = TypeMode(fb.retType)
        if ((let Some(fd) <- fb.funcDecl) && (let Some(pd) <- fd.propDecl)) {
            if (fd.isGetter) { retMode = PropertyMode(pd) }
            if (fd.isSetter) { paramModes = [PropertyMode(pd)] }
        }
    }

    private func TypeMode(t: Option<Type>): ASTMode {
        if (let Some(node) <- t) { return node.modal.map({ m => m.local }) ?? node.resolvedMode }
        return ASTMode.NOT
    }

    public var isC: Bool = false
    public var isClosureTy: Bool = false
    public var hasVariableLenArg: Bool = false
    public var noCast: Bool = false

    public init() {}
}

public class FuncTy <: Ty {
    private static let defaultConfig = FuncTyConfig()
    private let paramModes: Array<ASTMode>
    public let retMode: ASTMode

    public func ParamMode(i: Int64): ASTMode {
        return if (paramModes.isEmpty()) { ASTMode.NOT } else { paramModes[i] }
    }

    public func CopyConfig(): FuncTyConfig {
        let cfg = FuncTyConfig()
        if (!paramModes.isEmpty()) { cfg.paramModes = paramModes.clone() }
        cfg.retMode = retMode
        cfg.isC = isC
        cfg.isClosureTy = isClosureTy
        cfg.hasVariableLenArg = hasVariableLenArg
        cfg.noCast = noCast
        return cfg
    }

    public func SameModes(other: FuncTy): Bool {
        if (paramTys.size != other.paramTys.size || retMode != other.retMode) { return false }
        for (i in 0..paramTys.size) {
            if (ParamMode(i) != other.ParamMode(i)) { return false }
        }
        return true
    }

    public let paramTys: ArrayList<Ty>
    private var storedRetTy: Ty
    public mut prop retTy: Ty {
        get() { storedRetTy }
        set(value) {
            storedRetTy = value
            RefreshAggregateFlags()
        }
    }
    // Worker placeholder provenance survives signature edits without retaining old children.
    public let constructedWithPlaceholder: Bool

    public override prop typeArgs: ArrayList<Ty> {
        get() {
            let args = ArrayList<Ty>(TypeArgCount())
            args.add(all: paramTys)
            args.add(storedRetTy)
            return args
        }
    }

    public override func TypeArgCount(): Int64 { return paramTys.size + 1 }
    public override func TypeArgAt(i: Int64): Ty {
        return if (i == paramTys.size) { storedRetTy } else { paramTys[i] }
    }
    public var isC: Bool = false
    public var isClosureTy: Bool = false
    public var hasVariableLenArg: Bool = false
    public var noCast: Bool = false

    public init(paramVector: Array<Ty>, retType: Ty, cfg!: FuncTyConfig = defaultConfig) {
        super(TypeKind.TYPE_FUNC)
        paramTys = ArrayList<Ty>(paramVector.size)
        if (!cfg.paramModes.isEmpty() && cfg.paramModes.size != paramVector.size) {
            throw IllegalArgumentException("function parameter/mode arity mismatch")
        }
        paramModes = if (cfg.paramModes.isEmpty()) { cfg.paramModes } else { cfg.paramModes.clone() }
        retMode = cfg.retMode
        storedRetTy = retType
        name = "Function"
        isC = cfg.isC
        isClosureTy = cfg.isClosureTy
        hasVariableLenArg = cfg.hasVariableLenArg
        noCast = cfg.noCast
        var placeholder = retType.HasPlaceholder()
        var hasInv = retType.HasInvalidTy() || (!isC && hasVariableLenArg)
        var hasGen = retType.HasGeneric()
        var flags = retType.tyAggregateFlags
        for (param in paramVector) {
            placeholder = placeholder || param.HasPlaceholder()
            if (param.HasInvalidTy()) { hasInv = true }
            if (param.HasGeneric()) { hasGen = true }
            flags |= param.tyAggregateFlags
            paramTys.add(param)
        }
        constructedWithPlaceholder = placeholder
        invalid = hasInv
        generic = hasGen
        tyAggregateFlags = flags
    }

    public override func IsCFunc(): Bool {
        return isC
    }

    public override func String(): String {
        let parts = ArrayList<String>(0)
        for (i in 0..paramTys.size) { parts.add(paramTys[i].String() + ParamMode(i).Suffix()) }
        let params = JoinStrings(parts, ", ")
        let out = "(${params}) -> ${retTy.String()}" + retMode.Suffix()
        return if (isC) { "CFunc<" + out + ">" } else { out }
    }

    public override func Hash(): Int64 {
        var out = hashCombine(0, retTy.objectId.hashCode())
        for (paramTy in paramTys) {
            out = hashCombine(out, paramTy.objectId.hashCode())
        }
        for (i in 0..paramModes.size) {
            if (paramModes[i] != ASTMode.NOT) { out = hashCombine(out, i * 3 + Int64(paramModes[i].WireValue())) }
        }
        if (retMode != ASTMode.NOT) { out = hashCombine(out, Int64(retMode.WireValue())) }
        out = hashCombine(out, boolHash(isClosureTy))
        out = hashCombine(out, boolHash(isC))
        out = hashCombine(out, boolHash(hasVariableLenArg))
        out = hashCombine(out, boolHash(noCast))
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_FUNC))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightFunc) <- (right as FuncTy)) {
            if (!SameModes(rightFunc) || isC != rightFunc.isC || noCast != rightFunc.noCast ||
                hasVariableLenArg != rightFunc.hasVariableLenArg || isClosureTy != rightFunc.isClosureTy ||
                !refEq(retTy, rightFunc.retTy) || paramTys.size != rightFunc.paramTys.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < paramTys.size) {
                if (!refEq(paramTys[idx], rightFunc.paramTys[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}
