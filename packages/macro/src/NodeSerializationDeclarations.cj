package cjcj::macro_pkg

import cjcj::ast.{
    AnnotationKindIndex, GenericConstraint, MainDecl, OverflowStrategyName, PrimaryCtorDecl, PropDecl,
    SortModifierByPos, TypeAliasDecl
}
import cjcj::basic.Errorln
import cjcj::flatbuffers.FlatBufferOffset
import std.collection.*

extend NodeWriter {
    public func SerializeFuncParam(funcParam: Option<FuncParam>): FlatBufferOffset {
        SerializeFuncParam(funcParam ?? return 0u32)
    }

    public func SerializeFuncParam(funcParam: FuncParam): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(funcParam)
        let fbVarDeclBase = SerializeVarDecl(funcParam)
        let colonPos = FlatPosCreateHelper(funcParam.colonPos)
        let fbExpr = SerializeExpr(funcParam.assignment)
        let commaPos = FlatPosCreateHelper(funcParam.commaPos)
        let notMarkPos = FlatPosCreateHelper(funcParam.notMarkPos)
        return CreateFuncParam(builder, fbNodeBase, fbVarDeclBase, colonPos, fbExpr, commaPos, funcParam.isNamedParam,
            funcParam.isMemberParam, notMarkPos, funcParam.hasLetOrVar, MacroParam_NONE, 0u32)
    }

    public func SerializeDeclOfFuncParam(decl: FuncParam): FlatBufferOffset {
        let fbFuncParam = SerializeFuncParam(decl)
        return CreateDecl(builder, SerializeDeclBase(decl), AnyDecl_FUNC_PARAM, fbFuncParam)
    }

    public func SerializeDeclOfMacroExpandParam(decl: MacroExpandParam): FlatBufferOffset {
        let base = SerializeFuncParam(decl)
        let invocation = MacroInvocationCreateHelper(decl.invocation)
        let mepNode = CreateMacroExpandParam(builder, base, invocation)
        return CreateDecl(builder, SerializeDeclBase(decl), AnyDecl_MACRO_EXPAND_PARAM, mepNode)
    }

    public func SerializeBlock(block: Option<Block>): FlatBufferOffset {
        SerializeBlock(block ?? return 0u32)
    }

    public func SerializeBlock(block: Block): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(block)
        let leftCurPos = FlatPosCreateHelper(block.leftCurlPos)
        let rightCurPos = FlatPosCreateHelper(block.rightCurlPos)
        let unsafePos = FlatPosCreateHelper(block.unsafePos)
        let vecNode = ArrayList<FlatBufferOffset>()
        for (node in block.body) {
            let (kind, payload) = match (node) {
                case expr: Expr => (AnyNode_EXPR, SerializeExpr(expr))
                case decl: Decl => (AnyNode_DECL, SerializeDecl(decl))
                case _ =>
                    Errorln("Match Nothing in Block!")
                    continue
            }
            vecNode.add(CreateNode(builder, SerializeNodeBase(node), kind, payload))
        }
        let fbBody = builder.CreateVectorOffsets(vecNode)
        return CreateBlock(builder, fbNodeBase, leftCurPos, fbBody, rightCurPos, block.TestAttr(Attribute.UNSAFE),
            unsafePos)
    }

    public func SerializeFuncBody(funcBody: Option<FuncBody>): FlatBufferOffset {
        SerializeFuncBody(funcBody ?? return 0u32)
    }

    public func SerializeFuncBody(funcBody: FuncBody): FlatBufferOffset {
        let fbNodeBaseFnBody = SerializeNodeBase(funcBody)
        // The wire format requires a list even when recovery produced only the body.
        let paramList = funcBody.paramLists.get(0) ?? FuncParamList()
        let fbNodeBasePaList = SerializeNodeBase(paramList)
        let leftParenPos = FlatPosCreateHelper(paramList.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(paramList.rightParenPos)
        let vecNode = ArrayList<FlatBufferOffset>(paramList.params.size)
        for (param in paramList.params) {
            if (let Some(mep) <- (param as MacroExpandParam)) {
                vecNode.add(SerializeMacroExpandParam(mep))
            } else {
                vecNode.add(SerializeFuncParam(param))
            }
        }
        let receiver = if (let Some(modal) <- paramList.receiverModal) {
            CreateThisParam(builder, FlatPosCreateHelper(paramList.receiverPos),
                FlatPosCreateHelper(paramList.receiverCommaPos), SerializeModalInfo(modal))
        } else { 0u32 }
        let fbParamList = CreateFuncParamList(builder, fbNodeBasePaList, leftParenPos, builder.CreateVectorOffsets(vecNode),
            rightParenPos, receiver)
        let arrowPos = FlatPosCreateHelper(funcBody.doubleArrowPos)
        let colonPos = FlatPosCreateHelper(funcBody.colonPos)
        let fbRetType = SerializeType(funcBody.retType)
        let hasBody = funcBody.body.isSome()
        let fbBody = SerializeBlock(funcBody.body)
        let fbGeneric = SerializeGeneric(funcBody.generic)
        return CreateFuncBody(builder, fbNodeBaseFnBody, fbParamList, arrowPos, colonPos, fbRetType, hasBody, fbBody,
            fbGeneric)
    }

    public func SerializeDeclBase(decl: Decl): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(decl)
        let identifier = builder.CreateString(decl.identifier.GetRawText())
        let identifierPos = FlatPosCreateHelper(decl.identifier.GetRawPos())
        let keywordPos = FlatPosCreateHelper(decl.keywordPos)
        let fbAnnVec = FlatVectorCreateHelper(decl.annotations, { annotationItem: Annotation =>
            SerializeAnnotation(annotationItem)
        })
        let fbModVec = FlatVectorCreateHelper(SortModifierByPos(decl.modifiers), { mod: Modifier =>
            SerializeModifier(mod)
        })
        let generic = SerializeGeneric(decl.generic)
        let isConst = decl.IsConst()
        return CreateDeclBase(builder, fbNodeBase, identifier, identifierPos, keywordPos, fbAnnVec, fbModVec, generic,
            isConst)
    }

    public func SerializeVarDecl(varDecl: Option<VarDecl>): FlatBufferOffset {
        SerializeVarDecl(varDecl ?? return 0u32)
    }

    public func SerializeVarDecl(varDecl: VarDecl): FlatBufferOffset {
        let fbDeclBase = SerializeDeclBase(varDecl)
        let fbType = SerializeType(varDecl.typeNode)
        let colonPos = FlatPosCreateHelper(varDecl.colonPos)
        let initializer = SerializeExpr(varDecl.initializer)
        let assignPos = FlatPosCreateHelper(varDecl.assignPos)
        let isEnumConstruct = varDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
        let emptyKeyword = varDecl.parentPattern.isSome() || varDecl.isResourceVar
        return CreateVarDecl(builder, fbDeclBase, fbType, colonPos, initializer, assignPos, varDecl.isVar,
            isEnumConstruct, emptyKeyword)
    }

    public func SerializeFuncDecl(funcDecl: Option<FuncDecl>): FlatBufferOffset {
        SerializeFuncDecl(funcDecl ?? return 0u32)
    }

    public func SerializeFuncDecl(funcDecl: FuncDecl): FlatBufferOffset {
        let fbDeclBase = SerializeDeclBase(funcDecl)
        let leftParenPos = FlatPosCreateHelper(funcDecl.leftParenPos)
        let rightParenPos = FlatPosCreateHelper(funcDecl.rightParenPos)
        let fbFuncBody = SerializeFuncBody(funcDecl.funcBody)
        let isEnumConstruct = funcDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
        return CreateFuncDecl(builder, fbDeclBase, leftParenPos, rightParenPos, fbFuncBody, funcDecl.isSetter,
            funcDecl.isGetter, TokenKindIndex(funcDecl.op), isEnumConstruct)
    }

    public func SerializeMainDecl(mainDecl: MainDecl): FlatBufferOffset {
        let fbDeclBase = SerializeDeclBase(mainDecl)
        let fbFuncBody = SerializeFuncBody(mainDecl.funcBody)
        return CreateMainDecl(builder, fbDeclBase, fbFuncBody)
    }

    public func SerializeMacroDecl(macroDecl: MacroDecl): FlatBufferOffset {
        let fbDeclBase = SerializeDeclBase(macroDecl)
        let leftParenPos = FlatPosCreateHelper(Position(0u64, 0, 0))
        let rightParenPos = FlatPosCreateHelper(Position(0u64, 0, 0))
        let fbFuncBody = SerializeFuncBody(macroDecl.funcBody)
        return CreateMacroDecl(builder, fbDeclBase, leftParenPos, rightParenPos, fbFuncBody)
    }

    public func SerializeGenericParamDecl(genericParamDecl: Option<GenericParamDecl>): FlatBufferOffset {
        SerializeGenericParamDecl(genericParamDecl ?? return 0u32)
    }

    public func SerializeGenericParamDecl(genericParamDecl: GenericParamDecl): FlatBufferOffset {
        let fbBase = SerializeDeclBase(genericParamDecl)
        let commaPos = FlatPosCreateHelper(genericParamDecl.commaPos)
        return CreateGenericParamDecl(builder, fbBase, commaPos)
    }

    public func SerializeGenericConstraint(genericConstraint: Option<GenericConstraint>): FlatBufferOffset {
        SerializeGenericConstraint(genericConstraint ?? return 0u32)
    }

    public func SerializeGenericConstraint(genericConstraint: GenericConstraint): FlatBufferOffset {
        let fbBase = SerializeNodeBase(genericConstraint)
        let wherePos = FlatPosCreateHelper(genericConstraint.wherePos)
        let fbRefType = SerializeRefType(genericConstraint.refType)
        let operatorPos = FlatPosCreateHelper(genericConstraint.operatorPos)
        let fbUpperBounds = FlatVectorCreateHelper(genericConstraint.upperBounds, { typeItem: Type =>
            SerializeType(typeItem)
        })
        let bitAndPos = CreatePositionVector(genericConstraint.bitAndPos)
        let commaPos = FlatPosCreateHelper(genericConstraint.commaPos)
        return CreateGenericConstraint(builder, fbBase, wherePos, fbRefType, operatorPos, fbUpperBounds, bitAndPos,
            commaPos)
    }

    public func SerializeGeneric(generic: Option<Generic>): FlatBufferOffset {
        SerializeGeneric(generic ?? return 0u32)
    }

    public func SerializeGeneric(generic: Generic): FlatBufferOffset {
        let leftAnglePos = FlatPosCreateHelper(generic.leftAnglePos)
        let fbTypeParameters = FlatVectorCreateHelper(generic.typeParameters, { param: GenericParamDecl =>
            SerializeGenericParamDecl(param)
        })
        let rightAnglePos = FlatPosCreateHelper(generic.rightAnglePos)
        let fbGenericConstraints = FlatVectorCreateHelper(generic.genericConstraints, { constraint: GenericConstraint =>
            SerializeGenericConstraint(constraint)
        })
        return CreateGeneric(builder, leftAnglePos, fbTypeParameters, rightAnglePos, fbGenericConstraints, 0u32)
    }

    public func SerializeClassBody(classBody: Option<ClassBody>): FlatBufferOffset {
        SerializeClassBody(classBody ?? return 0u32)
    }

    public func SerializeClassBody(classBody: ClassBody): FlatBufferOffset {
        let fbBase = SerializeNodeBase(classBody)
        let leftCurlPos = FlatPosCreateHelper(classBody.leftCurlPos)
        let fbDecls = FlatVectorCreateHelper(classBody.decls, { declItem: Decl => SerializeDecl(declItem) })
        let rightCurlPos = FlatPosCreateHelper(classBody.rightCurlPos)
        return CreateClassBody(builder, fbBase, leftCurlPos, fbDecls, rightCurlPos)
    }

    public func SerializeClassDecl(decl: Decl): FlatBufferOffset {
        let classDecl = (decl as ClassDecl) ?? throw NoneValueException("Expected ClassDecl")
        let fbBase = SerializeDeclBase(classDecl)
        let upperBoundPos = FlatPosCreateHelper(classDecl.upperBoundPos)
        let fbSuperTypes = FlatVectorCreateHelper(classDecl.inheritedTypes, { typeItem: Type => SerializeType(typeItem) })
        let fbBody = SerializeClassBody(classDecl.body)
        let fbClassDecl = CreateClassDecl(builder, fbBase, upperBoundPos, fbSuperTypes, fbBody, 0u32)
        return CreateDecl(builder, fbBase, AnyDecl_CLASS_DECL, fbClassDecl)
    }

    public func SerializeInterfaceBody(interfaceBody: Option<InterfaceBody>): FlatBufferOffset {
        SerializeInterfaceBody(interfaceBody ?? return 0u32)
    }

    public func SerializeInterfaceBody(interfaceBody: InterfaceBody): FlatBufferOffset {
        let fbBase = SerializeNodeBase(interfaceBody)
        let leftCurlPos = FlatPosCreateHelper(interfaceBody.leftCurlPos)
        let fbDecls = FlatVectorCreateHelper(interfaceBody.decls, { declItem: Decl => SerializeDecl(declItem) })
        let rightCurlPos = FlatPosCreateHelper(interfaceBody.rightCurlPos)
        return CreateInterfaceBody(builder, fbBase, leftCurlPos, fbDecls, rightCurlPos)
    }

    public func SerializeInterfaceDecl(decl: Decl): FlatBufferOffset {
        let interfaceDecl = (decl as InterfaceDecl) ?? throw NoneValueException("Expected InterfaceDecl")
        let fbBase = SerializeDeclBase(interfaceDecl)
        let upperBoundPos = FlatPosCreateHelper(interfaceDecl.upperBoundPos)
        let fbSuperTypes = FlatVectorCreateHelper(interfaceDecl.inheritedTypes, { typeItem: Type =>
            SerializeType(typeItem)
        })
        let fbBody = SerializeInterfaceBody(interfaceDecl.body)
        let fbInterfaceDecl = CreateInterfaceDecl(builder, fbBase, upperBoundPos, fbSuperTypes, fbBody, 0u32)
        return CreateDecl(builder, fbBase, AnyDecl_INTERFACE_DECL, fbInterfaceDecl)
    }

    public func SerializePrimaryCtorDecl(decl: Decl): FlatBufferOffset {
        let primaryCtorDecl = (decl as PrimaryCtorDecl) ?? throw NoneValueException("Expected PrimaryCtorDecl")
        let fbBase = SerializeDeclBase(primaryCtorDecl)
        let fbFuncBody = SerializeFuncBody(primaryCtorDecl.funcBody)
        let fbPrimaryCtorDecl = CreatePrimaryCtorDecl(builder, fbBase, fbFuncBody)
        return CreateDecl(builder, fbBase, AnyDecl_PRIMARY_CTOR_DECL, fbPrimaryCtorDecl)
    }

    public func SerializeDecl(decl: Option<Decl>): FlatBufferOffset {
        SerializeDecl(decl ?? return 0u32)
    }

    public func SerializeDecl(decl: Decl): FlatBufferOffset {
        match ((decl.astKind, decl)) {
            case (ASTKind.VAR_DECL, variable: VarDecl) =>
                WrapDecl(decl, AnyDecl_VAR_DECL, SerializeVarDecl(variable))
            case (ASTKind.FUNC_DECL, function: FuncDecl) =>
                WrapDecl(decl, AnyDecl_FUNC_DECL, SerializeFuncDecl(function))
            case (ASTKind.MAIN_DECL, entry: MainDecl) =>
                WrapDecl(decl, AnyDecl_MAIN_DECL, SerializeMainDecl(entry))
            case (ASTKind.STRUCT_DECL, _) => SerializeStructDecl(decl)
            case (ASTKind.CLASS_DECL, _) => SerializeClassDecl(decl)
            case (ASTKind.INTERFACE_DECL, _) => SerializeInterfaceDecl(decl)
            case (ASTKind.PRIMARY_CTOR_DECL, _) => SerializePrimaryCtorDecl(decl)
            case (ASTKind.PROP_DECL, _) => SerializePropDecl(decl)
            case (ASTKind.ENUM_DECL, _) => SerializeEnumDecl(decl)
            case (ASTKind.TYPE_ALIAS_DECL, _) => SerializeTypeAliasDecl(decl)
            case (ASTKind.EXTEND_DECL, _) => SerializeExtendDecl(decl)
            case (ASTKind.MACRO_DECL, macroDecl: MacroDecl) =>
                WrapDecl(decl, AnyDecl_MACRO_DECL, SerializeMacroDecl(macroDecl))
            case (ASTKind.MACRO_EXPAND_DECL, expansion: MacroExpandDecl) =>
                WrapDecl(decl, AnyDecl_MACRO_EXPAND_DECL, SerializeMacroExpandDecl(expansion))
            case (ASTKind.FUNC_PARAM, param: FuncParam) => SerializeDeclOfFuncParam(param)
            case (ASTKind.MACRO_EXPAND_PARAM, param: MacroExpandParam) => SerializeDeclOfMacroExpandParam(param)
            case (ASTKind.VAR_WITH_PATTERN_DECL, _) => SerializeVarWithPatternDecl(decl)
            case _ =>
                Errorln("Decl Not Supported in Libast Yet\n")
                0u32
        }
    }

    private func WrapDecl(decl: Decl, kind: UInt8, payload: FlatBufferOffset): FlatBufferOffset {
        CreateDecl(builder, SerializeDeclBase(decl), kind, payload)
    }

    public func SerializeStructBody(structBody: Option<StructBody>): FlatBufferOffset {
        SerializeStructBody(structBody ?? return 0u32)
    }

    public func SerializeStructBody(structBody: StructBody): FlatBufferOffset {
        let fbNodeBase = SerializeNodeBase(structBody)
        let leftCurlPos = FlatPosCreateHelper(structBody.leftCurlPos)
        let fbDecls = FlatVectorCreateHelper(structBody.decls, { declItem: Decl => SerializeDecl(declItem) })
        let rightCurlPos = FlatPosCreateHelper(structBody.rightCurlPos)
        return CreateStructBody(builder, fbNodeBase, leftCurlPos, fbDecls, rightCurlPos)
    }

    public func SerializeStructDecl(decl: Decl): FlatBufferOffset {
        let structDecl = (decl as StructDecl) ?? throw NoneValueException("Expected StructDecl")
        let fbDeclBase = SerializeDeclBase(structDecl)
        let fbStructBody = SerializeStructBody(structDecl.body)
        let upperBoundPos = FlatPosCreateHelper(structDecl.upperBoundPos)
        let fbSuperTypes = FlatVectorCreateHelper(structDecl.inheritedTypes, { typeItem: Type => SerializeType(typeItem) })
        let fbStructDecl = CreateStructDecl(builder, fbDeclBase, fbStructBody, upperBoundPos, fbSuperTypes, 0u32)
        return CreateDecl(builder, fbDeclBase, AnyDecl_STRUCT_DECL, fbStructDecl)
    }

    public func SerializeVarWithPatternDecl(decl: Decl): FlatBufferOffset {
        let varWithPatternDecl = (decl as VarWithPatternDecl) ?? throw NoneValueException("Expected VarWithPatternDecl")
        let fbDeclBase = SerializeDeclBase(varWithPatternDecl)
        let typeValue = SerializeType(varWithPatternDecl.typeNode)
        let colonPos = FlatPosCreateHelper(varWithPatternDecl.colonPos)
        let initializer = SerializeExpr(varWithPatternDecl.initializer)
        let pattern = SerializePattern(varWithPatternDecl.irrefutablePattern)
        let assignPos = FlatPosCreateHelper(varWithPatternDecl.assignPos)
        let fbVarWithPatternDecl = CreateVarWithPatternDecl(builder, fbDeclBase, typeValue, colonPos, initializer,
            pattern, assignPos, varWithPatternDecl.isVar)
        return CreateDecl(builder, fbDeclBase, AnyDecl_VAR_WITH_PATTERN_DECL, fbVarWithPatternDecl)
    }

    public func SerializeEnumDecl(decl: Decl): FlatBufferOffset {
        let enumDecl = (decl as EnumDecl) ?? throw NoneValueException("Expected EnumDecl")
        let fbDeclBase = SerializeDeclBase(enumDecl)
        let leftCurlPos = FlatPosCreateHelper(enumDecl.leftCurlPos)
        let constructors = FlatVectorCreateHelper(enumDecl.constructors, { declItem: Decl => SerializeDecl(declItem) })
        let bitOrPosVector = CreatePositionVector(enumDecl.bitOrPosVector)
        let members = FlatVectorCreateHelper(enumDecl.members, { declItem: Decl => SerializeDecl(declItem) })
        let rightCurlPos = FlatPosCreateHelper(enumDecl.rightCurlPos)
        let upperBoundPos = FlatPosCreateHelper(enumDecl.upperBoundPos)
        let ellipsisPos = FlatPosCreateHelper(enumDecl.ellipsisPos)
        let fbSuperTypes = FlatVectorCreateHelper(enumDecl.inheritedTypes, { typeItem: Type => SerializeType(typeItem) })
        let fbEnumDecl = CreateEnumDecl(builder, fbDeclBase, enumDecl.hasArguments, leftCurlPos, constructors,
            bitOrPosVector, members, rightCurlPos, upperBoundPos, fbSuperTypes, enumDecl.hasEllipsis, ellipsisPos)
        return CreateDecl(builder, fbDeclBase, AnyDecl_ENUM_DECL, fbEnumDecl)
    }

    public func SerializePropDecl(decl: Decl): FlatBufferOffset {
        let propDecl = (decl as PropDecl) ?? throw NoneValueException("Expected PropDecl")
        let fbVarDecl = SerializeVarDecl(propDecl)
        let fbDeclBase = SerializeDeclBase(propDecl)
        let colonPos = FlatPosCreateHelper(propDecl.colonPos)
        let leftCurlPos = FlatPosCreateHelper(propDecl.leftCurlPos)
        let fbGetters = FlatVectorCreateHelper(propDecl.getters, { getter: FuncDecl => SerializeFuncDecl(getter) })
        let fbSetters = FlatVectorCreateHelper(propDecl.setters, { setter: FuncDecl => SerializeFuncDecl(setter) })
        let rightCurlPos = FlatPosCreateHelper(propDecl.rightCurlPos)
        let fbPropDecl = CreatePropDecl(builder, fbVarDecl, colonPos, leftCurlPos, fbGetters, fbSetters, rightCurlPos)
        return CreateDecl(builder, fbDeclBase, AnyDecl_PROP_DECL, fbPropDecl)
    }

    public func SerializeTypeAliasDecl(decl: Decl): FlatBufferOffset {
        let typeAliasDecl = (decl as TypeAliasDecl) ?? throw NoneValueException("Expected TypeAliasDecl")
        let fbDeclBase = SerializeDeclBase(typeAliasDecl)
        let assignPos = FlatPosCreateHelper(typeAliasDecl.assignPos)
        let typeValue = SerializeType(typeAliasDecl.typeNode)
        let fbTypeAliasDecl = CreateTypeAliasDecl(builder, fbDeclBase, assignPos, typeValue, 0u32)
        return CreateDecl(builder, fbDeclBase, AnyDecl_TYPE_ALIAS_DECL, fbTypeAliasDecl)
    }

    public func SerializeExtendDecl(decl: Decl): FlatBufferOffset {
        let extendDecl = (decl as ExtendDecl) ?? throw NoneValueException("Expected ExtendDecl")
        let fbDeclBase = SerializeDeclBase(extendDecl)
        let extendedType = SerializeType(extendDecl.extendedType)
        let upperBoundPos = FlatPosCreateHelper(extendDecl.upperBoundPos)
        let interfaces = FlatVectorCreateHelper(extendDecl.inheritedTypes, { typeItem: Type => SerializeType(typeItem) })
        let wherePos = FlatPosCreateHelper(extendDecl.wherePos)
        let leftCurlPos = FlatPosCreateHelper(extendDecl.leftCurlPos)
        let members = FlatVectorCreateHelper(extendDecl.members, { declItem: Decl => SerializeDecl(declItem) })
        let rightCurlPos = FlatPosCreateHelper(extendDecl.rightCurlPos)
        let fbExtendDecl = CreateExtendDecl(builder, fbDeclBase, extendedType, upperBoundPos, interfaces, wherePos,
            leftCurlPos, members, rightCurlPos)
        return CreateDecl(builder, fbDeclBase, AnyDecl_EXTEND_DECL, fbExtendDecl)
    }

    public func SerializeMacroExpandDecl(macroExpandDecl: Option<MacroExpandDecl>): FlatBufferOffset {
        SerializeMacroExpandDecl(macroExpandDecl ?? return 0u32)
    }

    public func SerializeMacroExpandDecl(macroExpandDecl: MacroExpandDecl): FlatBufferOffset {
        let base = SerializeDeclBase(macroExpandDecl)
        let invocation = MacroInvocationCreateHelper(macroExpandDecl.invocation)
        return CreateMacroExpandDecl(builder, base, invocation)
    }

    public func SerializeMacroExpandParam(mep: MacroExpandParam): FlatBufferOffset {
        let base = SerializeFuncParam(mep)
        let fbNodeBase = SerializeNodeBase(mep)
        let fbVarDeclBase = SerializeVarDecl(mep)
        let colonPos = FlatPosCreateHelper(mep.colonPos)
        let fbExpr = SerializeExpr(mep.assignment)
        let commaPos = FlatPosCreateHelper(mep.commaPos)
        let notMarkPos = FlatPosCreateHelper(mep.notMarkPos)
        let invocation = MacroInvocationCreateHelper(mep.invocation)
        let mepNode = CreateMacroExpandParam(builder, base, invocation)
        return CreateFuncParam(builder, fbNodeBase, fbVarDeclBase, colonPos, fbExpr, commaPos, mep.isNamedParam,
            mep.isMemberParam, notMarkPos, mep.hasLetOrVar, MacroParam_MACRO_EXPAND_PARAM, mepNode)
    }

    public func SerializeAnnotation(annotation: Option<Annotation>): FlatBufferOffset {
        SerializeAnnotation(annotation ?? return 0u32)
    }

    public func SerializeAnnotation(annotation: Annotation): FlatBufferOffset {
        let base = SerializeNodeBase(annotation)
        let kind = UInt16(AnnotationKindIndex(annotation.kind))
        let identPos = FlatPosCreateHelper(annotation.identifier.Begin())
        let identifier = builder.CreateString(annotation.identifier.Val())
        let lsquarePos = FlatPosCreateHelper(annotation.lsquarePos)
        let fbArgs = FlatVectorCreateHelper(annotation.args, { arg: FuncArg => SerializeFuncArg(arg) })
        let rsquarePos = FlatPosCreateHelper(annotation.rsquarePos)
        let overflowStrategy = builder.CreateString(OverflowStrategyName(annotation.overflowStrategy))
        let attrValues = ArrayList<String>()
        for (item in annotation.attrs) {
            attrValues.add(item.Value())
        }
        let fbAttrs = builder.CreateVectorOfStrings(attrValues)
        let condExpr = SerializeExpr(annotation.condExpr)
        return CreateAnnotation(builder, base, kind, identPos, identifier, fbArgs, overflowStrategy, fbAttrs, condExpr,
            lsquarePos, rsquarePos, annotation.isCompileTimeVisible)
    }

    public func SerializeModifier(modifier: Modifier): FlatBufferOffset {
        let base = SerializeNodeBase(modifier)
        let kind = UInt16(TokenKindIndex(modifier.modifier))
        return CreateModifier(builder, base, kind, modifier.isExplicit)
    }
}
