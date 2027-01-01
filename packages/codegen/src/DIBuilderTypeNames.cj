package cjcj::codegen

import cjcj::chir.*

extend DIBuilder {
    func GenerateTypeName(ty: ArenaTypeRef): String {
        if (ty.IsPrimitive()) {
            return ty.ToString()
        }
        match (ty.GetTypeKind()) {
            case TypeKind.TYPE_RAWARRAY => return GenerateRawArrayName((ty))
            case TypeKind.TYPE_TUPLE => return GenerateTupleName((ty))
            case TypeKind.TYPE_FUNC => return GenerateFuncName((ty))
            case TypeKind.TYPE_VARRAY => return GenerateVArrayName((ty))
            case TypeKind.TYPE_CPOINTER => return GenerateCPointerName((ty))
            case TypeKind.TYPE_CSTRING => return ty.ToString()
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                return GenerateCustomTypeName((ty))
            case TypeKind.TYPE_GENERIC => return GenerateGenericTypeName((ty))
            case TypeKind.TYPE_REFTYPE => return GenerateTypeName(ty.GetBaseType())
            case TypeKind.TYPE_VOID | TypeKind.TYPE_NOTHING | TypeKind.TYPE_UNIT => return "()"
            case _ => throw IllegalStateException("DIBuilder.GenerateTypeName unsupported type " + ty.ToString())
        }
    }

    private func GenerateRawArrayName(ty: ArenaTypeRef): String {
        var typeName = ""
        var suffix = ""
        var idx: UInt64 = 0u64
        while (idx < ty.GetDims()) {
            typeName += "RawArray<"
            suffix += ">"
            idx++
        }
        return typeName + GenerateTypeName(ty.GetElementType()) + suffix
    }

    private func GenerateTupleName(ty: ArenaTypeRef): String {
        var typeName = "Tuple<"
        for (arg in ty.GetTypeArgs()) {
            typeName += GenerateTypeName(arg) + ","
        }
        typeName = typeName[0..typeName.size - 1]
        return typeName + ">"
    }

    func GenerateFuncName(ty: ArenaTypeRef): String {
        var typeName = "("
        if (!ty.GetParamTypes().isEmpty()) {
            for (param in ty.GetParamTypes()) {
                typeName += GenerateTypeName(param) + ","
            }
            typeName = typeName[0..typeName.size - 1]
        }
        return typeName + ")->" + GenerateTypeName(ty.GetReturnType())
    }

    private func GenerateVArrayName(ty: ArenaTypeRef): String {
        return "VArray<" + GenerateTypeName(ty.GetElementType()) + ",$" + ty.GetSize().toString() + ">"
    }

    private func GenerateCPointerName(ty: ArenaTypeRef): String {
        var typeName = "CPointer<"
        for (arg in ty.GetTypeArgs()) {
            typeName += GenerateTypeName(arg) + ","
        }
        typeName = typeName[0..typeName.size - 1]
        return typeName + ">"
    }

    func GenerateCustomTypeName(ty: ArenaTypeRef, needPkgPrefix!: Bool = true): String {
        if (ty.IsAutoEnvBase()) {
            return GenerateClosureTypeName((ty))
        }
        let pkgName = ty.GetCustomTypeDef().GetPackageName()
        var typeName = if (needPkgPrefix) { pkgName + "::" } else { "" }
        typeName += ty.use.QualifiedIdentifier(ty.GetCustomTypeDef().row)
        if (!ty.GetTypeArgs().isEmpty()) {
            typeName += "<"
            for (arg in ty.GetTypeArgs()) {
                typeName += GenerateTypeName(arg) + ","
            }
            typeName = typeName[0..typeName.size - 1]
            typeName += ">"
        }
        return typeName
    }

    private func GenerateClosureTypeName(ty: ArenaTypeRef): String {
        var typeName = "("
        let (paramTypes, retType) = ClosureSignature(ty)
        if (!paramTypes.isEmpty()) {
            for (paramTy in paramTypes) {
                typeName += GenerateTypeName(paramTy) + ","
            }
            typeName = typeName[0..typeName.size - 1]
        }
        typeName += ")->"
        typeName += GenerateTypeName(retType)
        return typeName
    }

    private func GenerateGenericTypeName(ty: ArenaTypeRef): String {
        return GENERIC_PREFIX + ty.GetSrcCodeIdentifier()
    }
}
