package cjcj::chir

public class ChirArenaPrinter {
    public static func PrintPackage(pkg: ChirArenaWirePackage): String {
        ArenaTextPrinter(pkg).Run()
    }
}

private class ArenaTextPrinter {
    private let pkg: ChirArenaWirePackage
    private let types: ChirTypeReader
    private let text = StringBuilder()

    init(pkg: ChirArenaWirePackage) {
        this.pkg = pkg
        types = pkg.types
    }

    func Run(): String {
        text.append("ToCHIRPhase: ${PhaseToString(ToCHIRPhaseFromUInt8(pkg.phase))}\n")
        text.append("package: ${pkg.name}\n")
        let access = CHIRAccessLevelFromIndex(Int64(pkg.access))
        if (access != AccessLevel.INVALID) {
            text.append("packageAccessLevel: ${PackageAccessLevelToString(access)}\n")
        }
        for (id in pkg.definitions) { Definition(id) }
        for (id in pkg.globals) {
            let row = types.ReadGlobal(id)
            text.append("global ${Name(row.name, "@global", id)}: ${TypeName(row.typeId)}")
            match (row.initializerKind) {
                case 1 => text.append(" = ${Literal(row.initializer)}")
                case 2 => text.append(" = ${FunctionName(row.initializer)}")
                case _ => ()
            }
            text.append("\n")
        }
        if (pkg.initFunc != ARENA_INVALID_ID) { text.append("init ${FunctionName(pkg.initFunc)}\n") }
        if (pkg.literalInit != ARENA_INVALID_ID) { text.append("literal init ${FunctionName(pkg.literalInit)}\n") }
        for (body in pkg.functions) {
            let row = types.ReadFunction(body.FunctionId())
            text.append("func ${FunctionName(body.FunctionId())}: ${TypeName(row.signature)}")
            if (body.RootGroup() == ARENA_INVALID_ID) {
                text.append("\n")
            } else {
                text.append(" {\n")
                Group(body, body.RootGroup(), "  ")
                text.append("}\n")
            }
        }
        return text.toString()
    }

    private func Definition(id: DefId): Unit {
        let row = types.ReadDefinition(id)
        let kind = match (row.kind) {
            case 0 => "struct"
            case 1 => "enum"
            case 2 => if (row.isInterface) { "interface" } else { "class" }
            case _ => "extend"
        }
        text.append("${kind} ${Name(row.name, "!def", id)}")
        if (row.extendedType != ARENA_INVALID_ID) { text.append(" for ${TypeName(row.extendedType)}") }
        for (i in 0..row.parents.len) {
            text.append(if (i == 0) { " <: " } else { ", " })
            text.append(TypeName(types.DeclarationIdAt(row.parents, i)))
        }
        text.append("\n")
        for (i in 0..row.members.len) {
            let member = types.ReadMember(types.DeclarationIdAt(row.members, i))
            text.append("  field ${Name(member.name, "field", i)}: ${TypeName(member.typeId)}\n")
        }
        for (i in 0..row.constructors.len) {
            let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(row.constructors, i))
            text.append("  case ${Name(ctor.name, "case", i)}: ${TypeName(ctor.signature)}\n")
        }
    }

    private func Group(body: ChirBodyReader, id: GroupId, indent: String): Unit {
        let group = body.ReadGroup(id)
        text.append("${indent}group ${ValueName(body, group.value)}(")
        let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
        for (i in 0..params.len) {
            if (i != 0) { text.append(", ") }
            text.append(ValueName(body, body.IdAt(params, i)))
        }
        text.append(")")
        if (group.entry != ARENA_INVALID_ID) {
            text.append(" entry ${ValueName(body, body.ReadBlock(group.entry).value)}")
        }
        text.append("\n")
        let blocks = ArenaSpan(start: group.blockStart, len: group.blockLen)
        for (i in 0..blocks.len) {
            let block = body.ReadBlock(body.IdAt(blocks, i))
            text.append("${indent}block ${ValueName(body, block.value)}:\n")
            var expr = block.firstExpr
            while (expr != ARENA_INVALID_ID) {
                Instruction(body, expr, indent + "  ")
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func Instruction(body: ChirBodyReader, id: ExprId, indent: String): Unit {
        let row = body.ReadExpr(id)
        let kind = ArenaExprKind(row.kind)
        text.append(indent)
        if (row.result != ARENA_INVALID_ID) {
            text.append("${ValueName(body, row.result)}: ${TypeName(body.ReadValue(row.result).typeId)} = ")
        }
        text.append(ExprKindName(kind))
        let payload = body.Payload(id)
        match (ArenaOpcodePayload(kind)) {
            case ArenaPayloadFormat.Type =>
                text.append("<${TypeName(UInt32(body.WordAt(payload, 0)))}>")
            case ArenaPayloadFormat.Intrinsic =>
                text.append("<${IntrinsicKindName(ArenaIntrinsicKind(UInt16(body.WordAt(payload, 1))))}>")
            case ArenaPayloadFormat.IndexPath =>
                for (i in 0..payload.len) { text.append("[${body.WordAt(payload, i)}]") }
            case ArenaPayloadFormat.NamePath =>
                let path = ArenaSpan.Unpack(body.WordAt(payload, 0))
                for (i in 0..path.len) { text.append(".${types.ReadString(body.IdAt(path, i))}") }
            case _ => ()
        }
        let first = body.FirstSuccessor(id)
        for (i in 0..body.OperandCount(id)) {
            text.append(if (i == first) { " -> " } else if (i == 0) { " " } else { ", " })
            if (kind == ExprKind.MULTIBRANCH && i > first) {
                text.append("${body.WordAt(payload, i - first)}: ")
            }
            text.append(ValueName(body, body.Operand(id, i)))
        }
        if (kind == ExprKind.DEBUGEXPR) {
            let source = UInt32(body.WordAt(payload, 0))
            if (source != ARENA_INVALID_ID) { text.append(", ${types.ReadString(source)}") }
        } else if (kind == ExprKind.INLINE_ASM) {
            let tpl = UInt32(body.WordAt(payload, 0))
            let con = UInt32(body.WordAt(payload, 1))
            let tplStr = if (tpl != ARENA_INVALID_ID) { types.ReadString(tpl) } else { "" }
            let conStr = if (con != ARENA_INVALID_ID) { types.ReadString(con) } else { "" }
            text.append(" \"${tplStr}\", \"${conStr}\"")
        }
        text.append("\n")
        let children = body.OwnedGroups(id)
        for (i in 0..children.len) { Group(body, body.IdAt(children, i), indent + "  ") }
    }

    private func TypeName(id: ChirTypeId): String {
        if (id == ARENA_INVALID_ID) { return "?" }
        let row = types.ReadType(id)
        let kind = ArenaWireTypeKind(row.kind)
        let name = if (row.defId != ARENA_INVALID_ID) {
            Name(types.ReadDefinition(row.defId).name, "!def", row.defId)
        } else { Name(row.nameId, TypeKindName(kind), 0, numbered: false) }
        if (row.argLen == 0) { return name }
        let args = Array<String>(Int64(row.argLen), { i => TypeName(types.TypeArgument(id, UInt32(i))) })
        if (kind == TypeKind.TYPE_FUNC) {
            return "(" + String.join(args[..(args.size - 1)], delimiter: ", ") + ") -> " + args[args.size - 1]
        }
        if (kind == TypeKind.TYPE_VARRAY) { return "${name}<${args[0]}, ${row.auxBits}>" }
        if (kind == TypeKind.TYPE_RAWARRAY) { return "${name}<${args[0]}> (dims=${row.auxBits})" }
        return name + "<" + String.join(args, delimiter: ", ") + ">"
    }

    private func Name(id: StrId, prefix: String, number: UInt32, numbered!: Bool = true): String {
        if (id != ARENA_INVALID_ID) {
            let name = types.ReadString(id)
            if (!name.isEmpty()) { return name }
        }
        return if (numbered) { prefix + number.toString() } else { prefix }
    }

    private func FunctionName(id: FuncId): String { Name(types.ReadFunction(id).name, "@func", id) }

    private func ValueName(body: ChirBodyReader, id: ValId): String {
        if (id == ARENA_INVALID_ID) { return "?" }
        let tag = ArenaValueTag(id)
        let row = body.ReadValue(id)
        return match (tag) {
            case 2 => Literal(row.meta)
            case 3 => Name(types.ReadGlobal(row.meta).name, "@global", row.meta)
            case 4 => FunctionName(row.meta)
            case 5 => Name(body.ValueNames(id)[0], "^bb", row.meta)
            case 6 => Name(body.ValueNames(id)[0], "^g", row.meta)
            case _ => Name(body.ValueNames(id)[0], "%", ArenaValueIndex(id))
        }
    }

    private func Literal(id: ConstId): String {
        let row = types.ReadConstant(id)
        return match (row.kind) {
            case 0 => "null"
            case 1 => if (row.bits == 0) { "false" } else { "true" }
            case 2 =>
                if (TypeKindName(ArenaWireTypeKind(types.ReadType(row.typeId).kind)).startsWith("UInt")) {
                    row.bits.toString()
                } else { BCHIRCellFromUInt64(row.bits).toString() }
            case 3 => Float64.fromBits(row.bits).toString()
            case 4 => "Rune(${row.bits})"
            case 5 => "\"" + types.ReadString(UInt32(row.bits)).replace("\\", "\\\\").replace("\"", "\\\"")
                .replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + "\""
            case 6 => "()"
            case _ => "?"
        }
    }
}
