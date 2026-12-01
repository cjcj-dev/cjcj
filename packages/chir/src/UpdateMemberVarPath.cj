package cjcj::chir

import cjcj::utils.{CJC_NULLPTR_CHECK, ProfileRecorder}
import std.collection.*

public class UpdateMemberVarPath {
    private let builder: CHIRBuilder

    public init(builder: CHIRBuilder) {
        this.builder = builder
    }

    public func RunOnPackage(pkg: Package): Unit {
        try (recorder = ProfileRecorder("Canonicalization", "UpdateMemberVarPath")) {
            let rewrite = MemberPathRewrite(builder)
            for (fn in pkg.GetGlobalFuncsWithBody()) {
                if (let Some(body) <- fn.GetBody()) {
                    rewrite.UpdateBlockGroup(body)
                }
            }
        }
    }
}

private class MemberPathRewrite {
    private let builder: CHIRBuilder
    // Only the layout lookup is reusable: substitution refreshes interned modal generic bounds.
    private let fields = HashMap<Int64, HashMap<String, (Type, UInt64)>>()

    init(builder: CHIRBuilder) { this.builder = builder }

    func UpdateBlockGroup(group: BlockGroup): Unit {
        for (block in group.GetBlocks()) {
            for (expr in block.GetExpressions()) {
                UpdateExpression(expr)
                for (subGroup in expr.GetBlockGroups()) {
                    UpdateBlockGroup(subGroup)
                }
            }
        }
    }

    private func UpdateExpression(expr: Expression): Unit {
        if (let Some(get) <- (expr as GetElementByName)) {
            UpdateToGetElementRef(get)
        } else if (let Some(store) <- (expr as StoreElementByName)) {
            UpdateToStoreElementRef(store)
        } else if (let Some(field) <- (expr as FieldByName)) {
            UpdateToField(field)
        }
    }

    private func UpdateToGetElementRef(expr: GetElementByName): Unit {
        let location = expr.GetLocation()
        let locationType = (location.GetType().getOrThrow().StripAllRefs() as CustomType).getOrThrow()
        let path = ChangeNameToPath(locationType, expr.GetNames())
        let parent = expr.GetParentBlock().getOrThrow()
        let replacement = builder.CreateGetElementRef(expr.GetResult().getOrThrow().GetType().getOrThrow(), location, path, parent)
        replacement.CopyBaseInfoFrom(expr)
        let rawResult = expr.GetResult().getOrThrow()
        let replacementResult = replacement.GetResult().getOrThrow()
        replacementResult.CopyBaseInfoFrom(rawResult)
        replacementResult.AppendAttributeInfo(rawResult.GetAttributeInfo())
        expr.ReplaceWith(replacement)
    }

    private func UpdateToStoreElementRef(expr: StoreElementByName): Unit {
        let location = expr.GetLocation()
        let locationType = (location.GetType().getOrThrow().StripAllRefs() as CustomType).getOrThrow()
        let path = ChangeNameToPath(locationType, expr.GetNames())
        let parent = expr.GetParentBlock().getOrThrow()
        let replacement = builder.CreateStoreElementRef(expr.GetValue(), location, path, parent)
        replacement.CopyBaseInfoFrom(expr)
        let rawResult = expr.GetResult().getOrThrow()
        let replacementResult = replacement.GetResult().getOrThrow()
        replacementResult.CopyBaseInfoFrom(rawResult)
        replacementResult.AppendAttributeInfo(rawResult.GetAttributeInfo())
        expr.ReplaceWith(replacement)
    }

    private func UpdateToField(expr: FieldByName): Unit {
        let base = expr.GetBase()
        let locationType = (base.GetType().getOrThrow().StripAllRefs() as CustomType).getOrThrow()
        let path = ChangeNameToPath(locationType, expr.GetNames())
        let parent = expr.GetParentBlock().getOrThrow()
        let replacement = builder.CreateField(expr.GetResult().getOrThrow().GetType().getOrThrow(), base, path, parent)
        replacement.CopyBaseInfoFrom(expr)
        let rawResult = expr.GetResult().getOrThrow()
        let replacementResult = replacement.GetResult().getOrThrow()
        replacementResult.CopyBaseInfoFrom(rawResult)
        replacementResult.AppendAttributeInfo(rawResult.GetAttributeInfo())
        expr.ReplaceWith(replacement)
    }

    private func ChangeNameToPath(rootType: CustomType, names: ArrayList<String>): ArrayList<UInt64> {
        let path = ArrayList<UInt64>()
        var current: Option<CustomType> = rootType
        for (name in names) {
            CJC_NULLPTR_CHECK(current)
            let baseType = current.getOrThrow()
            let indexAndType = GetIndexByName(baseType, name)
            path.add(indexAndType[1])
            current = indexAndType[0] as CustomType
        }
        return path
    }

    private func GetIndexByName(baseType: CustomType, name: String): (Type, UInt64) {
        let instMap = HashMap<Int64, (GenericType, Type)>()
        baseType.GetInstMap(instMap, builder)
        let (rawType, index) = GetRawField(baseType, name)
        return (ReplaceRawGenericArgType(rawType, instMap, builder), index)
    }

    private func GetRawField(baseType: CustomType, name: String): (Type, UInt64) {
        let layout = if (let Some(cached) <- fields.get(baseType.objectId)) {
            cached
        } else {
            let fresh = HashMap<String, (Type, UInt64)>()
            fields[baseType.objectId] = fresh
            fresh
        }
        if (let Some(result) <- layout.get(name)) { return result }
        var rawType: Option<Type> = None
        let allMemberVars = baseType.GetCustomTypeDef().GetAllInstanceVars()
        var index = allMemberVars.size
        while (index > 0) {
            index--
            if (allMemberVars[index].name == name) {
                rawType = allMemberVars[index].ty
                break
            }
        }
        CJC_NULLPTR_CHECK(rawType)
        let result = (rawType.getOrThrow(), UInt64(index))
        layout[name] = result
        return result
    }
}
