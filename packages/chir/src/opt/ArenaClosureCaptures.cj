package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

extend ArenaClosureConversionPass {
    private func CollectGenerics(ty: ChirTypeId, result: ArrayList<ChirTypeId>): Unit {
        let row = types.ReadType(ty)
        if (row.kind == ccGenericKind || row.kind == ccThisKind) {
            if (!result.contains(ty)) { result.add(ty) }
            return
        }
        for (arg in Args(ty)) { CollectGenerics(arg, result) }
    }

    private func TypeName(ty: ChirTypeId): String {
        let row = types.ReadType(ty)
        let kind = arenaClosureTypeKinds[Int64(row.kind)]
        let mode = if (row.modal == 1) { " @local?" } else if (row.modal == 2) { " @local!" } else { "" }
        let args = Args(ty)
        let name = match (kind) {
            case TypeKind.TYPE_GENERIC => "Generic-" + Name(row.nameId)
            case TypeKind.TYPE_REFTYPE => TypeName(args[0]) + "&"
            case TypeKind.TYPE_TUPLE => "Tuple(" + String.join(args.map(TypeName), delimiter: ",") + ")"
            case TypeKind.TYPE_FUNC =>
                let params = args[0..args.size - 1].map(TypeName)
                let variadic = if ((row.flags & 3) == 3) { AppendArrays(params, ["..."]) } else { params }
                let text = "(" + String.join(variadic, delimiter: ", ") + ") -> " + TypeName(args[args.size - 1])
                if ((row.flags & 2) != 0) { "CFunc<" + text + ">" } else { text }
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT =>
                TypeKindName(kind) + "-" + DefinitionName(row) +
                    (if (args.size == 0) { "" } else { "<" + String.join(args.map(TypeName), delimiter: ", ") + ">" })
            case TypeKind.TYPE_RAWARRAY =>
                var name = TypeName(args[0])
                for (_ in 0..row.auxBits) { name = "RawArray<" + name + ">" }
                name
            case TypeKind.TYPE_VARRAY => "VArray<" + TypeName(args[0]) + ", $" + row.auxBits.toString() + ">"
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_BOXTYPE => TypeKindName(kind) + "<" + TypeName(args[0]) + ">"
            case _ => TypeKindName(kind)
        }
        return name + mode
    }

    private func HasCopyableInterface(ty: ChirTypeId): Bool {
        let row = types.ReadType(StripRefs(ty))
        if (row.kind != ccClassKind) { return false }
        let def = types.ReadDefinition(row.defId)
        if (Name(def.packageName) == "std.core" && Name(def.sourceName) == "Copyable") { return true }
        for (parent in Decls(def.parents)) {
            if (parent != def.superClass && HasCopyableInterface(parent)) { return true }
        }
        return false
    }

    private func CopyableStructExtensions(): HashSet<DefId> {
        if (let Some(defs) <- copyableStructExtensions) { return defs }
        let defs = HashSet<DefId>()
        // CR01 carries extension rows separately from the extended definitions.
        for (id in 0..types.DefinitionCount()) {
            let extension = types.ReadDefinition(id)
            if (extension.kind != 3 || extension.extendedType == ARENA_INVALID_ID) { continue }
            let target = types.ReadType(extension.extendedType)
            if (target.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { continue }
            for (parent in Decls(extension.parents)) {
                if (HasCopyableInterface(parent)) { defs.add(target.defId); break }
            }
        }
        copyableStructExtensions = Some(defs)
        return defs
    }

    // Match Type.IsCopyable using the arena's type and declaration rows.
    private func IsCopyable(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        let kind = arenaClosureTypeKinds[Int64(row.kind)]
        if (row.kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) &&
            row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { return true }
        match (kind) {
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING | TypeKind.TYPE_VOID | TypeKind.TYPE_VARRAY => return true
            case TypeKind.TYPE_TUPLE =>
                for (arg in Args(ty)) { if (!IsCopyable(arg)) { return false } }
                return true
            case TypeKind.TYPE_STRUCT =>
                let def = types.ReadDefinition(row.defId)
                if (def.isCStruct) { return true }
                for (parent in Decls(def.parents)) { if (HasCopyableInterface(parent)) { return true } }
                for (parent in Decls(def.extendInterfaces)) { if (HasCopyableInterface(parent)) { return true } }
                return CopyableStructExtensions().contains(row.defId)
            case TypeKind.TYPE_GENERIC =>
                for (i in 0..row.auxLen) { if (HasCopyableInterface(types.TypeAuxiliary(ty, i))) { return true } }
            case _ => ()
        }
        return false
    }

    private func ReachableAfterAllocation(body: ChirFuncArena, alloc: ExprId, edge: UInt32): HashSet<BlockId> {
        let start = body.ReadValue(body.Operand(alloc, body.FirstSuccessor(alloc) + edge)).meta
        let pending = ArrayList<BlockId>([start])
        let reached = HashSet<BlockId>()
        reached.add(start)
        var i = 0
        while (i < pending.size) {
            let term = body.ReadBlock(pending[i]).lastExpr
            i++
            // A retry starts a new allocation, with its own success and exception paths.
            if (term == ARENA_INVALID_ID || term == alloc) { continue }
            for (j in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let successor = body.ReadValue(body.Operand(term, j)).meta
                if (reached.add(successor)) { pending.add(successor) }
            }
        }
        return reached
    }

    private func ReturnCopyPoints(body: ChirFuncArena, group: GroupId, alloc: ExprId, box: ValId): Array<(ExprId, ValId)> {
        let normal = ReachableAfterAllocation(body, alloc, 0)
        let exceptional = ReachableAfterAllocation(body, alloc, 1)
        let copies = ArrayList<(ExprId, ValId)>()
        var hasBox = ARENA_INVALID_ID
        var boxSlot = ARENA_INVALID_ID
        for (block in Blocks(body, group)) {
            let term = body.ReadBlock(block).lastExpr
            if (!normal.contains(block) || term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.EXIT) {
                continue
            }
            var currentBox = box
            if (exceptional.contains(block)) {
                if (hasBox == ARENA_INVALID_ID) { (hasBox, boxSlot) = TrackReturnBox(body, group, alloc, box) }
                let loc = body.ReadExpr(term).packedLoc
                let flag = Insert(body, block, term, ExprKind.LOAD, [hasBox],
                    ty: types.TypeArgument(ValueType(body, hasBox), 0), loc: loc)
                let copyExit = body.CreateBlock(group)
                let rawExit = body.CreateBlock(group)
                // Keep the copy after all effects in the original exit block.
                body.MoveExpr(term, copyExit)
                currentBox = Insert(body, copyExit, term, ExprKind.LOAD, [boxSlot], ty: ValueType(body, box), loc: loc)
                body.AppendExpr(rawExit, ExprKind.EXIT, [], loc: loc)
                body.AppendExpr(block, ExprKind.BRANCH, [flag, body.ReadBlock(copyExit).value,
                    body.ReadBlock(rawExit).value], payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))], loc: loc)
            }
            copies.add((term, currentBox))
        }
        return copies.toArray()
    }

    private func TrackReturnBox(body: ChirFuncArena, group: GroupId, alloc: ExprId, box: ValId): (ValId, ValId) {
        let allocBlock = body.ReadLink(alloc).parent
        let loc = body.ReadExpr(alloc).packedLoc
        let originalEntry = body.ReadGroup(group).entry
        let entryRow = body.ReadBlock(originalEntry)
        // Allocate the slots once even when a backedge targets the original entry.
        let entry = if (entryRow.predLen == 0) { originalEntry } else {
            let preheader = body.CreateBlock(group)
            body.SetGroupEntry(group, preheader)
            body.AppendExpr(preheader, ExprKind.GOTO, [entryRow.value], loc: loc)
            preheader
        }
        let boolType = MakeType(UInt8(TypeKindIndex(TypeKind.TYPE_BOOLEAN)), [])
        let firstEntry = body.ReadBlock(entry).firstExpr
        let hasBox = Insert(body, entry, firstEntry, ExprKind.ALLOCATE, [],
            ty: Ref(boolType), payload: [UInt64(boolType)], loc: loc)
        // Both lowerers initialize an allocated reference slot to null.
        let boxType = ValueType(body, box)
        let boxSlot = Insert(body, entry, firstEntry, ExprKind.ALLOCATE, [],
            ty: Ref(boxType), payload: [UInt64(boxType)], loc: loc)
        // Reset for each attempt, including a retry after a successful allocation.
        let clear = BoolConstant(body, allocBlock, alloc, boolType, false, loc)
        Insert(body, allocBlock, alloc, ExprKind.STORE, [clear, hasBox], loc: loc)
        let first = body.FirstSuccessor(alloc)
        let normal = body.Operand(alloc, first)
        let successor = body.ReadValue(normal).meta
        let row = body.ReadBlock(successor)
        let success = if (row.predLen > 1 || normal == body.Operand(alloc, first + 1)) {
            let edge = body.CreateBlock(group)
            body.ReplaceSuccessor(alloc, 0, edge)
            body.AppendExpr(edge, ExprKind.GOTO, [normal], loc: loc)
            edge
        } else { successor }
        let firstSuccess = body.ReadBlock(success).firstExpr
        Insert(body, success, firstSuccess, ExprKind.STORE, [box, boxSlot], loc: loc)
        let set = BoolConstant(body, success, firstSuccess, boolType, true, loc)
        Insert(body, success, firstSuccess, ExprKind.STORE, [set, hasBox], loc: loc)
        return (hasBox, boxSlot)
    }

    private func BoolConstant(body: ChirFuncArena, block: BlockId, before: ExprId, ty: ChirTypeId, value: Bool,
        loc: UInt64): ValId {
        var row = ConstSlot()
        row.kind = UInt8(LiteralKindIndex(LiteralKind.BOOL))
        row.typeId = ty
        row.bits = if (value) { 1u64 } else { 0u64 }
        let literal = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternConstant(row))
        return Insert(body, block, before, ExprKind.CONSTANT, [literal], ty: ty, loc: loc)
    }

    func BoxMutableCapture(body: ChirFuncArena, capture: ValId): ValId {
        let row = body.ReadValue(capture)
        let ty = row.typeId
        if (ArenaValueTag(capture) != ARENA_LOCAL || types.ReadType(ty).kind != ccRefKind ||
            row.defExpr == ARENA_INVALID_ID) { return capture }
        let alloc = row.defExpr
        let op = ArenaKind(body, alloc)
        if (op != ExprKind.ALLOCATE && op != ExprKind.TRY_ALLOCATE) { return capture }
        let valueType = types.TypeArgument(ty, 0)
        let kind = types.ReadType(valueType).kind
        if (kind == ccClassKind || kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))) { return capture }
        let name = "$Captured_" + TypeName(valueType)
        let visible = ArrayList<ChirTypeId>()
        CollectGenerics(valueType, visible)
        let def = if (let Some(existing) <- classes.get(name)) { existing } else {
            let id = AddClass(name, visible.toArray(), object, ClosureClassKind.CAPTURED_BOX)
            AddMember(id, "value", valueType)
            if (HasModalType(valueType)) { defFlags[Int64(id)] |= ccDefFlagModalBox }
            id
        }
        let block = body.ReadLink(alloc).parent
        let underlying = StripRefs(valueType)
        let modal = types.ReadType(underlying).modal
        let mode = if (modal != 0 && !IsCopyable(underlying)) { modal } else { 0u8 }
        let classTy = ClassType(def, visible.toArray(), mode: mode)
        let loc = body.ReadExpr(alloc).packedLoc
        let box = if (op == ExprKind.TRY_ALLOCATE) {
            // Keep the existing success and exception edges on the boxed allocation.
            body.UpdateValueType(capture, Ref(classTy))
            body.SetExprPayload(alloc, [UInt64(classTy)])
            capture
        } else {
            let box = Insert(body, block, alloc, ExprKind.ALLOCATE, [], ty: Ref(classTy),
                payload: [UInt64(classTy)], loc: loc, valueMeta: 0)
            let (nameId, sourceName) = body.ValueNames(capture)
            body.SetValueMetadata(box, Ref(classTy), 0, 0, name: nameId, sourceName: sourceName)
            box
        }
        for (user in Users(body, capture)) {
            let parent = body.ReadLink(user).parent
            if (ArenaKind(body, user) == ExprKind.STORE && body.Operand(user, 1) == capture &&
                body.Operand(user, 0) != capture) {
                Rewrite(body, user, ExprKind.STORE_ELEMENT_REF, [body.Operand(user, 0), box], [0u64])
            } else {
                let field = Insert(body, parent, user, ExprKind.GET_ELEMENT_REF, [box], ty: ty, payload: [0u64])
                ReplaceOperands(body, user, capture, field)
            }
        }
        let group = body.ReadBlock(block).group
        let groupRow = body.ReadGroup(group)
        if (groupRow.returnValue == capture) {
            let slot = if (op == ExprKind.TRY_ALLOCATE) {
                let slot = Insert(body, block, alloc, ExprKind.ALLOCATE, [], ty: ty, payload: [UInt64(valueType)], loc: loc)
                body.SetGroupParameters(group, Ids(body, ArenaSpan(start: groupRow.paramStart, len: groupRow.paramLen)),
                    returnValue: slot)
                slot
            } else { capture }
            let copies = if (op == ExprKind.TRY_ALLOCATE) { ReturnCopyPoints(body, group, alloc, box) }
                else { Expressions(body, group).map({ point => (point, box) }) }
            for ((point, currentBox) in copies) {
                if (op == ExprKind.ALLOCATE && ArenaKind(body, point) != ExprKind.EXIT) { continue }
                let parent = body.ReadLink(point).parent
                let loc = body.ReadExpr(point).packedLoc
                let field = Insert(body, parent, point, ExprKind.GET_ELEMENT_REF, [currentBox], ty: ty,
                    payload: [0u64], loc: loc)
                let current = Insert(body, parent, point, ExprKind.LOAD, [field], ty: valueType, loc: loc)
                Insert(body, parent, point, ExprKind.STORE, [current, slot], loc: loc)
            }
        } else if (op == ExprKind.ALLOCATE) { body.RemoveExpr(alloc) }
        return box
    }
}
