package cjcj::macro_pkg

import cjcj::ast.{ASTModalInfo, ASTMode, ASTKindName}
import cjcj::basic.Errorln
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset}
import std.collection.*

public let INITIAL_FILE_SIZE: Int64 = 65536

private func appendU32LE(out: ArrayList<UInt8>, value: UInt32): Unit {
    out.add(UInt8(UInt64(value) & 0xff))
    out.add(UInt8((UInt64(value) >> 8) & 0xff))
    out.add(UInt8((UInt64(value) >> 16) & 0xff))
    out.add(UInt8((UInt64(value) >> 24) & 0xff))
}

public class NodeWriter {
    let builder: FlatBufferBuilder = FlatBufferBuilder()
    let bufferData: ArrayList<UInt8> = ArrayList<UInt8>()
    let nodePtr: Node

    public init(nodePtr: Node) {
        this.nodePtr = nodePtr
    }
}

extend NodeWriter {
    public func FlatPosCreateHelper(pos: Position): ArrayList<UInt8> {
        return positionBytes(pos)
    }

    public func CreatePositionVector(positions: ArrayList<Position>): FlatBufferOffset {
        let values = ArrayList<ArrayList<UInt8>>()
        for (position in positions) {
            values.add(FlatPosCreateHelper(position))
        }
        return builder.CreateVectorOfStructs(values, elementSize: 12, alignment: 4)
    }

    public func FlatVectorCreateHelper<T>(input: ArrayList<T>, funcPtr: (T) -> FlatBufferOffset): FlatBufferOffset {
        let offsets = ArrayList<FlatBufferOffset>()
        for (element in input) {
            offsets.add(funcPtr(element))
        }
        return builder.CreateVectorOffsets(offsets)
    }

    public func SerializeNodeBase(node: Node): FlatBufferOffset {
        let beginPos = FlatPosCreateHelper(node.begin)
        let endPos = FlatPosCreateHelper(node.end)
        let astKind = builder.CreateString(ASTKindName(node.astKind))
        return CreateNodeBase(builder, beginPos, endPos, astKind)
    }

    func SerializeModalInfo(info: Option<ASTModalInfo>): FlatBufferOffset {
        SerializeModalInfo(info ?? return 0u32)
    }

    func SerializeModalInfo(modal: ASTModalInfo): FlatBufferOffset {
        // StdAstFormat reserves zero for NONE and uses a different ordering from CJO.
        let mode = match (modal.local) {
            case ASTMode.NOT => 1u8
            case ASTMode.HALF => 2u8
            case ASTMode.FULL => 3u8
        }
        return CreateModalInfo(builder, FlatPosCreateHelper(modal.atPos), FlatPosCreateHelper(modal.localPos), mode)
    }

    public func TokensVectorCreateHelper(tokenVector: ArrayList<Token>): ArrayList<FlatBufferOffset> {
        let vecToken = ArrayList<FlatBufferOffset>()
        let escapes = GetEscapeTokenKinds()
        for (token in tokenVector) {
            let kind = UInt16(TokenKindIndex(token.kind))
            let value = builder.CreateString(token.Value())
            let hasEscape = ContainsTokenKind(escapes, token.kind) && token.Begin() + token.Value().size + 1 == token.End()
            let pos = FlatPosCreateHelper(if (hasEscape) { token.Begin() + 1 } else { token.Begin() })
            vecToken.add(CreateToken(builder, kind, value, pos, token.delimiterNum, token.isSingleQuote, hasEscape))
        }
        return vecToken
    }

    public func MacroInvocationCreateHelper(macroInvocation: MacroInvocation): FlatBufferOffset {
        let fullName = builder.CreateString(macroInvocation.macroCallDiagInfo.fullName)
        let identifier = builder.CreateString(macroInvocation.macroCallDiagInfo.identifier)
        let identifierPos = FlatPosCreateHelper(macroInvocation.macroCallDiagInfo.identifierPos)
        let leftSquarePos = FlatPosCreateHelper(macroInvocation.leftSquarePos)
        let rightSquarePos = FlatPosCreateHelper(macroInvocation.rightSquarePos)
        let leftParenPos = FlatPosCreateHelper(macroInvocation.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(macroInvocation.rightParenPos)
        let atPos = FlatPosCreateHelper(macroInvocation.atPos)
        let attrsTokens = TokensVectorCreateHelper(macroInvocation.attrs)
        let attrs = builder.CreateVectorOffsets(attrsTokens)
        let argsTokens = TokensVectorCreateHelper(macroInvocation.args)
        let args = builder.CreateVectorOffsets(argsTokens)
        let decl = SerializeDecl(macroInvocation.decl)
        return CreateMacroInvocation(builder, fullName, identifier, identifierPos, leftSquarePos, rightSquarePos,
            leftParenPos, rightParenPos, atPos, attrs, args, decl, macroInvocation.hasParenthesis,
            macroInvocation.isCompileTimeVisible)
    }

    private func SerializeRoot(): Option<FlatBufferOffset> {
        let (kind, payload) = match (nodePtr) {
            case expr: Expr => (AnyNode_EXPR, SerializeExpr(expr))
            case pattern: Pattern => (AnyNode_PATTERN, SerializePattern(pattern))
            case decl: Decl => (AnyNode_DECL, SerializeDecl(decl))
            case typeNode: Type => (AnyNode_TYPE, SerializeType(typeNode))
            case file: File => (AnyNode_FILE, SerializeFile(file))
            case anno: Annotation => (AnyNode_ANNOTATION, SerializeAnnotation(anno))
            case _ =>
                Errorln("nodePtr not supported type")
                return None
        }
        Some(CreateNode(builder, SerializeNodeBase(nodePtr), kind, payload))
    }

    @OverflowWrapping
    public func ExportNode(): CPointer<UInt8> {
        try {
            bufferData.clear()
            if (let Some(fbNode) <- SerializeRoot()) {
                builder.Finish(fbNode)
                let payload = builder.GetBufferArray()
                appendU32LE(bufferData, UInt32(payload.size + 4))
                for (byte in payload) {
                    bufferData.add(byte)
                }
            }
            let rawPtr = AllocCrtBytes(bufferData.size)
            if (rawPtr.isNull()) {
                Errorln("Memory Allocation Failed.")
                return rawPtr
            }
            for ((index, byte) in bufferData.enumerate()) {
                unsafe { rawPtr.write(index, byte) }
            }
            return rawPtr
        } finally {
            builder.close()
        }
    }
}
