package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

extend ArenaClosureConversionPass {
    func ConvertGlobals(): Unit {
        for (id in 0..types.GlobalCount()) {
            var row = types.ReadGlobal(id)
            row.typeId = ConvertType(row.typeId)
            if (row.initializerKind == 1) {
                var constant = types.ReadConstant(row.initializer)
                constant.typeId = ConvertType(constant.typeId)
                row.initializer = types.InternConstant(constant)
            }
            types.SetGlobal(id, row)
        }
    }

    private func ConvertDeclTypesSpan(span: ArenaSpan): ArenaSpan {
        if (span.len == 0) { return span }
        var changed = false
        for (i in 0..span.len) {
            let ty = types.DeclarationIdAt(span, i)
            if (ConvertType(ty) != ty) { changed = true; break }
        }
        if (!changed) { return span }
        let updated = Array<UInt32>(Int64(span.len), { i => ConvertType(types.DeclarationIdAt(span, UInt32(i))) })
        return types.StoreDeclarationIds(updated)
    }

    func ConvertDeclarations(): Unit {
        while (normalizedFunctions < types.FunctionCount() || normalizedDefinitions < types.DefinitionCount() ||
            normalizedGenerics < types.TypeCount()) {
            while (normalizedFunctions < types.FunctionCount()) {
                let funcId = normalizedFunctions
                var row = types.ReadFunction(funcId)
                let newSig = ConvertSignature(row.signature, genericMethod: row.sourceName == genericMethodName)
                let newSrcSig = ConvertSignature(row.sourceSignature)
                if (newSig != row.signature || newSrcSig != row.sourceSignature) {
                    row.signature = newSig
                    row.sourceSignature = newSrcSig
                    types.SetFunction(funcId, row)
                }
                normalizedFunctions++
            }
            while (normalizedDefinitions < types.DefinitionCount()) {
                let defId = normalizedDefinitions
                var row = types.ReadDefinition(defId)
                if (!ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    let oldSuper = row.superClass
                    let oldExt = row.extendedType
                    let oldParents = row.parents
                    let oldExtIfaces = row.extendInterfaces
                    let oldCtors = row.constructors
                    let oldVtables = row.vtables
                    row.superClass = ConvertType(row.superClass)
                    row.extendedType = ConvertType(row.extendedType)
                    row.parents = ConvertDeclTypesSpan(row.parents)
                    row.extendInterfaces = ConvertDeclTypesSpan(row.extendInterfaces)
                    for (i in 0..row.members.len) {
                        let member = types.DeclarationIdAt(row.members, i)
                        let oldTy = types.ReadMember(member).typeId
                        let newTy = ConvertType(oldTy)
                        if (newTy != oldTy) { types.UpdateMemberType(member, newTy) }
                    }
                    if (row.constructors.len != 0) {
                        var ctorChanged = false
                        let ctors = Array<UInt32>(Int64(row.constructors.len), repeat: 0u32)
                        for (i in 0..row.constructors.len) {
                            let ctor = types.DeclarationIdAt(row.constructors, i)
                            var constructor = types.ReadEnumConstructor(ctor)
                            let signature = ConvertSignature(constructor.signature)
                            let payloads = ConvertDeclTypesSpan(constructor.payloadTypes)
                            if (signature == constructor.signature &&
                                payloads.start == constructor.payloadTypes.start &&
                                payloads.len == constructor.payloadTypes.len) {
                                ctors[Int64(i)] = ctor
                            } else {
                                ctorChanged = true
                                constructor.signature = signature
                                constructor.payloadTypes = payloads
                                let id = types.AddEnumConstructor(constructor)
                                if (let Some(extra) <- pkg.wireMetadata.ctors.get(ctor)) { pkg.wireMetadata.ctors[id] = extra }
                                ctors[Int64(i)] = id
                            }
                        }
                        if (ctorChanged) { row.constructors = types.StoreDeclarationIds(ctors) }
                    }
                    if (row.vtables.len != 0) {
                        var vtChanged = false
                        let vts = Array<UInt32>(Int64(row.vtables.len), repeat: 0u32)
                        for (i in 0..row.vtables.len) {
                            let vt = types.DeclarationIdAt(row.vtables, i)
                            let convertedVt = ConvertVTable(vt)
                            if (convertedVt != vt) { vtChanged = true }
                            vts[Int64(i)] = convertedVt
                        }
                        if (vtChanged) { row.vtables = types.StoreDeclarationIds(vts) }
                    }
                    if (row.superClass != oldSuper || row.extendedType != oldExt ||
                        row.parents.start != oldParents.start || row.extendInterfaces.start != oldExtIfaces.start ||
                        row.constructors.start != oldCtors.start || row.vtables.start != oldVtables.start) {
                        types.SetDefinition(defId, row)
                    }
                }
                normalizedDefinitions++
            }
            while (normalizedGenerics < types.TypeCount()) {
                let typeId = normalizedGenerics
                let row = types.ReadType(typeId)
                if (row.kind == ccGenericKind && row.auxLen != 0) {
                    var changed = false
                    for (i in 0..row.auxLen) {
                        let bound = types.TypeAuxiliary(typeId, i)
                        if (ConvertType(bound, concrete: false) != bound) { changed = true; break }
                    }
                    if (changed) {
                        let bounds = Array<ChirTypeId>(Int64(row.auxLen), { i => ConvertType(types.TypeAuxiliary(typeId, UInt32(i)), concrete: false) })
                        types.SetTypeAuxiliary(typeId, bounds)
                    }
                }
                normalizedGenerics++
            }
        }
    }

    private func ConvertVTable(id: UInt32): UInt32 {
        var table = types.ReadVTable(id)
        let parent = ConvertType(table.parent)
        var changed = parent != table.parent
        table.parent = parent
        let methods = ArrayList<UInt32>(Int64(table.methods.len))
        for (i in 0..table.methods.len) {
            let slot = types.DeclarationIdAt(table.methods, i)
            var row = types.ReadVirtualMethod(slot)
            let sig = ConvertSignature(row.signature)
            let original = ConvertSignature(row.originalType, genericMethod: row.name == genericMethodName)
            let mParent = ConvertType(row.parent)
            let ret = ConvertType(row.returnType)
            if (sig == row.signature && original == row.originalType && mParent == row.parent && ret == row.returnType) {
                methods.add(slot)
                continue
            }
            changed = true
            row.signature = sig
            row.originalType = original
            row.parent = mParent
            row.returnType = ret
            methods.add(types.AddVirtualMethod(row))
        }
        if (!changed) { return id }
        table.methods = types.StoreDeclarationIds(methods.toArray())
        return types.AddVTable(table)
    }
}
