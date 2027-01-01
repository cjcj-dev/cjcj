package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList

enum ArenaArrayMethod {
    | Other
    | Init
    | Slice
    | Size
    | SizeField
    | Access
    | StringSize
    | StringLengthField
    | ArrayListSize
    | ArrayListSizeAddr
}

class ArenaArrayNames {
    let core: StrId
    let collection: StrId
    let array: StrId
    let string: StrId
    let arrayList: StrId
    let ctor: StrId
    let slice: StrId
    let length: StrId
    let lengthField: StrId
    let stringLengthField: StrId
    let arrayListSizeField: StrId
    let get: StrId
    let index: StrId

    init(strings: ChirStringTable) {
        core = strings.Intern("std.core")
        collection = strings.Intern("std.collection")
        array = strings.Intern("Array")
        string = strings.Intern("String")
        arrayList = strings.Intern("ArrayList")
        ctor = strings.Intern("init")
        slice = strings.Intern("slice")
        length = strings.Intern("$sizeget")
        lengthField = strings.Intern("len")
        stringLengthField = strings.Intern("length")
        arrayListSizeField = strings.Intern("mySize")
        get = strings.Intern("get")
        index = strings.Intern("[]")
    }

    func IsArray(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsArrayType(body.Types(), body.Types().ReadType(ty))
    }

    func IsArrayType(types: ChirTypeReader, row: TypeSlot): Bool {
        if (row.defId == ARENA_INVALID_ID || row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { return false }
        let decl = types.ReadDefinition(row.defId)
        return decl.packageName == core && decl.sourceName == array
    }

    func IsString(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsStringType(body.Types(), body.Types().ReadType(ty))
    }

    func IsStringType(types: ChirTypeReader, row: TypeSlot): Bool {
        if (row.defId == ARENA_INVALID_ID || row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { return false }
        let decl = types.ReadDefinition(row.defId)
        return decl.packageName == core && decl.sourceName == string
    }

    func IsArrayList(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsArrayListType(body.Types(), ty)
    }

    func IsArrayListType(types: ChirTypeReader, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        var cur = types.ReadType(ty)
        if (cur.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) && cur.argLen > 0) {
            let elem = types.TypeArgument(ty, 0)
            if (elem == ARENA_INVALID_ID) { return false }
            cur = types.ReadType(elem)
        }
        if (cur.defId == ARENA_INVALID_ID || cur.kind != UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))) { return false }
        let decl = types.ReadDefinition(cur.defId)
        return decl.packageName == collection && decl.sourceName == arrayList
    }

    func ArrayMethod(body: ChirFuncArena, e: ExprId, kind: ExprKind): ArenaArrayMethod {
        if (kind == ExprKind.FIELD) {
            let types = body.Types()
            let ty = body.ReadValue(body.Operand(e, 0)).typeId
            let path = body.Payload(e)
            if (path.len == 1) {
                if (IsArray(body, ty)) {
                    let members = types.ReadDefinition(types.ReadType(ty).defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == lengthField) {
                        return ArenaArrayMethod.SizeField
                    }
                } else if (IsString(body, ty)) {
                    let members = types.ReadDefinition(types.ReadType(ty).defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == stringLengthField) {
                        return ArenaArrayMethod.StringLengthField
                    }
                }
            }
        }
        if (kind == ExprKind.GET_ELEMENT_REF) {
            let types = body.Types()
            let ty = body.ReadValue(body.Operand(e, 0)).typeId
            let path = body.Payload(e)
            if (path.len == 1 && IsArrayList(body, ty)) {
                var baseRow = types.ReadType(ty)
                if (baseRow.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) && baseRow.argLen > 0) {
                    baseRow = types.ReadType(types.TypeArgument(ty, 0))
                }
                if (baseRow.defId != ARENA_INVALID_ID) {
                    let members = types.ReadDefinition(baseRow.defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == arrayListSizeField) {
                        return ArenaArrayMethod.ArrayListSizeAddr
                    }
                }
            }
        }
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return ArenaArrayMethod.Other }
        let callee = body.Operand(e, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return ArenaArrayMethod.Other }
        let types = body.Types()
        let fn = types.ReadFunction(body.ReadValue(callee).meta)
        if (fn.owner == ARENA_INVALID_ID || fn.signature == ARENA_INVALID_ID ||
            ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.STATIC)) { return ArenaArrayMethod.Other }
        let ownerTy = types.ReadDefinition(fn.owner).typeId
        let args = types.ReadType(fn.signature).argLen
        let name = fn.sourceName
        if (fn.packageName == core && IsString(body, ownerTy)) {
            if (name == length && args == 2) { return ArenaArrayMethod.StringSize }
            return ArenaArrayMethod.Other
        }
        if (fn.packageName == collection && IsArrayList(body, ownerTy)) {
            if (name == length && args == 2) { return ArenaArrayMethod.ArrayListSize }
            return ArenaArrayMethod.Other
        }
        if (fn.packageName != core || !IsArray(body, ownerTy)) { return ArenaArrayMethod.Other }
        let i64 = { i: UInt32 => types.ReadType(types.TypeArgument(fn.signature, i)).kind == UInt8(TypeKindIndex(TypeKind.TYPE_INT64)) }
        if (name == ctor) { return ArenaArrayMethod.Init }
        if (name == slice && args == 4 && i64(1) && i64(2)) { return ArenaArrayMethod.Slice }
        if (name == length && args == 2) { return ArenaArrayMethod.Size }
        if (((name == get && args == 3) || (name == index && args >= 3)) && i64(1)) { return ArenaArrayMethod.Access }
        return ArenaArrayMethod.Other
    }
}
