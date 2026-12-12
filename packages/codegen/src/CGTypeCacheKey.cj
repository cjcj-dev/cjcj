package cjcj::codegen

import cjcj::chir.Type

@OverflowWrapping
func CGTypeCacheHash(extraInfo: TypeExtraInfo): Int64 {
    var result = extraInfo.addrspace.hashCode()
    result = result * 131 + if (extraInfo.isMethod) { 1 } else { 0 }
    result = result * 131 + if (extraInfo.isStaticMethod) { 1 } else { 0 }
    result = result * 131 + if (extraInfo.allowBasePtr) { 1 } else { 0 }
    result = result * 131 + if (extraInfo.forWrapper) { 1 } else { 0 }
    result = result * 131 + if (extraInfo.forWithTIWrapper) { 1 } else { 0 }
    for (ty in extraInfo.instantiatedParamTypes) {
        result = result * 131 + ty.hashCode()
    }
    return result
}

// Mirrors CGType::TypeExtraInfo and TypeExtraInfoHasher in CodeGen/Base/CGTypes/CGType.h:285-335.
public struct CGTypeCacheKey <: Hashable & Equatable<CGTypeCacheKey> {
    private let addrspace: UInt32
    private let isMethod: Bool
    private let isStaticMethod: Bool
    private let allowBasePtr: Bool
    private let forWrapper: Bool
    private let forWithTIWrapper: Bool
    private let instantiatedParamTypes: Array<Type>
    private let hashValue: Int64

    public init(extraInfo: TypeExtraInfo) {
        addrspace = extraInfo.addrspace
        isMethod = extraInfo.isMethod
        isStaticMethod = extraInfo.isStaticMethod
        allowBasePtr = extraInfo.allowBasePtr
        forWrapper = extraInfo.forWrapper
        forWithTIWrapper = extraInfo.forWithTIWrapper
        instantiatedParamTypes = extraInfo.instantiatedParamTypes.toArray()
        hashValue = CGTypeCacheHash(extraInfo)
    }

    public operator func ==(right: CGTypeCacheKey): Bool {
        if (instantiatedParamTypes.size != right.instantiatedParamTypes.size || addrspace != right.addrspace ||
            isMethod != right.isMethod || isStaticMethod != right.isStaticMethod ||
            allowBasePtr != right.allowBasePtr || forWrapper != right.forWrapper ||
            forWithTIWrapper != right.forWithTIWrapper) {
            return false
        }
        var idx: Int64 = 0
        while (idx < instantiatedParamTypes.size) {
            if (instantiatedParamTypes[idx] != right.instantiatedParamTypes[idx]) {
                return false
            }
            idx++
        }
        return true
    }

    public operator func !=(right: CGTypeCacheKey): Bool {
        return !(this == right)
    }

    public func hashCode(): Int64 {
        return hashValue
    }

    public operator func ==(extraInfo: TypeExtraInfo): Bool {
        if (instantiatedParamTypes.size != extraInfo.instantiatedParamTypes.size ||
            addrspace != extraInfo.addrspace || isMethod != extraInfo.isMethod ||
            isStaticMethod != extraInfo.isStaticMethod || allowBasePtr != extraInfo.allowBasePtr ||
            forWrapper != extraInfo.forWrapper || forWithTIWrapper != extraInfo.forWithTIWrapper) {
            return false
        }
        var idx: Int64 = 0
        while (idx < instantiatedParamTypes.size) {
            if (instantiatedParamTypes[idx] != extraInfo.instantiatedParamTypes[idx]) {
                return false
            }
            idx++
        }
        return true
    }
}
