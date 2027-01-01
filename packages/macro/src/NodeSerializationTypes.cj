package cjcj::macro_pkg

import cjcj::basic.Errorln
import cjcj::flatbuffers.FlatBufferOffset

extend NodeWriter {
    public func SerializeTypeBase(typeNode: Type): FlatBufferOffset {
        let fbBase = SerializeNodeBase(typeNode)
        let commaPos = FlatPosCreateHelper(typeNode.commaPos)
        let bitAndPos = FlatPosCreateHelper(typeNode.bitAndPos)
        let typeParameterName = builder.CreateString(typeNode.GetTypeParameterNameRawText())
        let colonPos = FlatPosCreateHelper(typeNode.colonPos)
        let typePos = FlatPosCreateHelper(typeNode.typePos)
        return CreateTypeBase(builder, fbBase, commaPos, typeParameterName, colonPos, typePos, bitAndPos,
            SerializeModalInfo(typeNode.modal))
    }

    public func SerializeRefType(refType: Option<RefType>): FlatBufferOffset {
        SerializeRefType(refType ?? return 0u32)
    }

    public func SerializeRefType(refType: RefType): FlatBufferOffset {
        let fbTypeBase = SerializeTypeBase(refType)
        let refValue = refType.ref
        let identifier = builder.CreateString(refValue.identifier.GetRawText())
        let identifierPos = FlatPosCreateHelper(refValue.identifier.GetRawPos())
        let fbRef = CreateReference(builder, identifier, identifierPos)
        let leftAnglePos = FlatPosCreateHelper(refType.leftAnglePos)
        let fbTypeVec = FlatVectorCreateHelper(refType.typeArguments, { typeItem: Type => SerializeType(typeItem) })
        let rightAnglePos = FlatPosCreateHelper(refType.rightAnglePos)
        return CreateRefType(builder, fbTypeBase, fbRef, leftAnglePos, fbTypeVec, rightAnglePos)
    }

    public func SerializeRefType(typeNode: Type): FlatBufferOffset {
        let refType = (typeNode as RefType) ?? throw NoneValueException("Expected RefType")
        let fbRefType = SerializeRefType(refType)
        return CreateType(builder, SerializeTypeBase(refType), AnyType_REF_TYPE, fbRefType)
    }

    public func SerializePrimitiveType(primitiveType: Option<PrimitiveType>): FlatBufferOffset {
        SerializePrimitiveType(primitiveType ?? return 0u32)
    }

    public func SerializePrimitiveType(primitiveType: PrimitiveType): FlatBufferOffset {
        let fbTypeBase = SerializeTypeBase(primitiveType)
        let fbTypeStr = builder.CreateString(primitiveType.str)
        let typeKind = UInt16(TypeKindIndex(primitiveType.kind))
        return CreatePrimitiveType(builder, fbTypeBase, fbTypeStr, typeKind)
    }

    public func SerializePrimitiveType(typeNode: Type): FlatBufferOffset {
        let primitiveType = (typeNode as PrimitiveType) ?? throw NoneValueException("Expected PrimitiveType")
        let fbPrimType = SerializePrimitiveType(primitiveType)
        return CreateType(builder, SerializeTypeBase(primitiveType), AnyType_PRIMITIVE_TYPE, fbPrimType)
    }

    public func SerializeThisType(typeNode: Type): FlatBufferOffset {
        let thisType = (typeNode as ThisType) ?? throw NoneValueException("Expected ThisType")
        let fbTypeBase = SerializeTypeBase(thisType)
        let fbThisType = CreateThisType(builder, fbTypeBase)
        return CreateType(builder, fbTypeBase, AnyType_THIS_TYPE, fbThisType)
    }

    public func SerializeParenType(typeNode: Type): FlatBufferOffset {
        let parenType = (typeNode as ParenType) ?? throw NoneValueException("Expected ParenType")
        let fbTypeBase = SerializeTypeBase(parenType)
        let leftParenPos = FlatPosCreateHelper(parenType.leftParenPos)
        let ptype = SerializeType(parenType.innerType)
        let rightParenPos = FlatPosCreateHelper(parenType.rightParenPos)
        let fbParenType = CreateParenType(builder, fbTypeBase, leftParenPos, ptype, rightParenPos)
        return CreateType(builder, fbTypeBase, AnyType_PAREN_TYPE, fbParenType)
    }

    public func SerializeQualifiedType(typeNode: Type): FlatBufferOffset {
        let qualifiedType = (typeNode as QualifiedType) ?? throw NoneValueException("Expected QualifiedType")
        let fbTypeBase = SerializeTypeBase(qualifiedType)
        let baseType = SerializeType(qualifiedType.baseType)
        let dotPos = FlatPosCreateHelper(qualifiedType.dotPos)
        let fieldStr = builder.CreateString(qualifiedType.field.GetRawText())
        let fieldPos = FlatPosCreateHelper(qualifiedType.field.GetRawPos())
        let leftAnglePos = FlatPosCreateHelper(qualifiedType.leftAnglePos)
        let typeArguments = FlatVectorCreateHelper(qualifiedType.typeArguments, { typeItem: Type =>
            SerializeType(typeItem)
        })
        let rightAnglePos = FlatPosCreateHelper(qualifiedType.rightAnglePos)
        let fbQualifiedType = CreateQualifiedType(builder, fbTypeBase, baseType, dotPos, fieldStr, fieldPos,
            leftAnglePos, typeArguments, rightAnglePos)
        return CreateType(builder, fbTypeBase, AnyType_QUALIFIED_TYPE, fbQualifiedType)
    }

    public func SerializeOptionType(typeNode: Type): FlatBufferOffset {
        let optionType = (typeNode as OptionType) ?? throw NoneValueException("Expected OptionType")
        let fbTypeBase = SerializeTypeBase(optionType)
        let componentType = SerializeType(optionType.componentType)
        let questVector = CreatePositionVector(optionType.questVector)
        let fbOptionType = CreateOptionType(builder, fbTypeBase, componentType, Int64(optionType.questNum), questVector)
        return CreateType(builder, fbTypeBase, AnyType_OPTION_TYPE, fbOptionType)
    }

    public func SerializeTupleType(typeNode: Type): FlatBufferOffset {
        let tupleType = (typeNode as TupleType) ?? throw NoneValueException("Expected TupleType")
        let fbTypeBase = SerializeTypeBase(tupleType)
        let fieldTypes = FlatVectorCreateHelper(tupleType.fieldTypes, { typeItem: Type => SerializeType(typeItem) })
        let leftParenPos = FlatPosCreateHelper(tupleType.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(tupleType.rightParenPos)
        let commaPosVector = CreatePositionVector(tupleType.commaPosVector)
        if (tupleType.commaPosVector.size == 0) {
            Errorln("Legacy tuple type syntax no longer allowed after version 0.28.4, use ',' instead.")
        }
        let fbTupleType = CreateTupleType(builder, fbTypeBase, fieldTypes, leftParenPos, rightParenPos,
            commaPosVector)
        return CreateType(builder, fbTypeBase, AnyType_TUPLE_TYPE, fbTupleType)
    }

    public func SerializeFuncType(typeNode: Type): FlatBufferOffset {
        let funcType = (typeNode as FuncType) ?? throw NoneValueException("Expected FuncType")
        let fbTypeBase = SerializeTypeBase(funcType)
        let leftParenPos = FlatPosCreateHelper(funcType.leftParenPos)
        let fbTypeVec = FlatVectorCreateHelper(funcType.paramTypes, { typeItem: Type => SerializeType(typeItem) })
        let rightParenPos = FlatPosCreateHelper(funcType.rightParenPos)
        let arrowPos = FlatPosCreateHelper(funcType.arrowPos)
        let fbRetType = SerializeType(funcType.retType)
        let fbFuncType = CreateFuncType(builder, fbTypeBase, leftParenPos, fbTypeVec, rightParenPos, arrowPos,
            fbRetType, funcType.isC)
        return CreateType(builder, fbTypeBase, AnyType_FUNC_TYPE, fbFuncType)
    }

    public func SerializeVArrayType(typeNode: Type): FlatBufferOffset {
        let vArrayType = (typeNode as VArrayType) ?? throw NoneValueException("Expected VArrayType")
        let fbTypeBase = SerializeTypeBase(vArrayType)
        let varrayPos = FlatPosCreateHelper(vArrayType.varrayPos)
        let leftAnglePos = FlatPosCreateHelper(vArrayType.leftAnglePos)
        let typeArgument = SerializeType(vArrayType.typeArgument)
        let constantType = SerializeType(vArrayType.constantType)
        let rightAnglePos = FlatPosCreateHelper(vArrayType.rightAnglePos)
        let fbVArrayType = CreateVArrayType(builder, fbTypeBase, varrayPos, leftAnglePos, typeArgument, constantType,
            rightAnglePos)
        return CreateType(builder, fbTypeBase, AnyType_VARRAY_TYPE, fbVArrayType)
    }

    public func SerializeConstantType(typeNode: Type): FlatBufferOffset {
        let constantType = (typeNode as ConstantType) ?? throw NoneValueException("Expected ConstantType")
        let fbTypeBase = SerializeTypeBase(constantType)
        let constantExpr = SerializeExpr(constantType.constantExpr)
        let dollarPos = FlatPosCreateHelper(constantType.dollarPos)
        let fbConstantType = CreateConstantType(builder, fbTypeBase, constantExpr, dollarPos)
        return CreateType(builder, fbTypeBase, AnyType_CONSTANT_TYPE, fbConstantType)
    }

    public func SerializeType(typeNode: Option<Type>): FlatBufferOffset {
        SerializeType(typeNode ?? return 0u32)
    }

    public func SerializeType(typeNode: Type): FlatBufferOffset {
        match (typeNode.astKind) {
            case ASTKind.REF_TYPE => SerializeRefType(typeNode)
            case ASTKind.PRIMITIVE_TYPE => SerializePrimitiveType(typeNode)
            case ASTKind.FUNC_TYPE => SerializeFuncType(typeNode)
            case ASTKind.THIS_TYPE => SerializeThisType(typeNode)
            case ASTKind.PAREN_TYPE => SerializeParenType(typeNode)
            case ASTKind.QUALIFIED_TYPE => SerializeQualifiedType(typeNode)
            case ASTKind.OPTION_TYPE => SerializeOptionType(typeNode)
            case ASTKind.TUPLE_TYPE => SerializeTupleType(typeNode)
            case ASTKind.VARRAY_TYPE => SerializeVArrayType(typeNode)
            case ASTKind.CONSTANT_TYPE => SerializeConstantType(typeNode)
            case _ =>
                Errorln("Type Not Supported in Libast Yet\n")
                0u32
        }
    }
}
