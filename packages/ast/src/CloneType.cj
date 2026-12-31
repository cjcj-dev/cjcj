package cjcj::ast

extend ASTCloner {
    private func cloneRefType(node: Option<RefType>, visitFunc: (Node, Node) -> Unit): Option<RefType> {
        if (let Some(value) <- node) {
            return CloneNode(value, visitFunc) as RefType
        }
        return None
    }

    func CloneType(node: Option<Type>, visitFunc: (Node, Node) -> Unit): Option<Type> {
        if (let Some(value) <- node) {
            return CloneType(value, visitFunc)
        }
        return None
    }

    func CloneType(source: Type, visitFunc: (Node, Node) -> Unit): Type {
        let target: Type = match (source) {
            case src: RefType => CloneRefType(src, visitFunc)
            case src: PrimitiveType =>
                let primitive = PrimitiveType()
                primitive.str = src.str
                primitive.kind = src.kind
                primitive
            case src: ParenType => CloneParenType(src, visitFunc)
            case src: QualifiedType => CloneQualifiedType(src, visitFunc)
            case src: OptionType => CloneOptionType(src, visitFunc)
            case src: FuncType => CloneFuncType(src, visitFunc)
            case src: TupleType => CloneTupleType(src, visitFunc)
            case src: ConstantType => CloneConstantType(src, visitFunc)
            case src: VArrayType => CloneVArrayType(src, visitFunc)
            case _: ThisType => ThisType(source.begin)
            case _: InvalidType => InvalidType(source.begin)
            case _ => Type()
        }
        target.commaPos = source.commaPos
        target.bitAndPos = source.bitAndPos
        target.typeParameterName = source.typeParameterName
        target.typeParameterNameIsRawId = source.typeParameterNameIsRawId
        target.typePos = source.typePos
        target.colonPos = source.colonPos
        target.aliasTy = source.aliasTy
        target.modal = source.modal
        CopyNodeField(source, target)
        visitFunc(source, target)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneGenericConstraint(
        source: GenericConstraint, visitFunc: (Node, Node) -> Unit): GenericConstraint {
        let target = GenericConstraint()
        CopyNodeField(source, target)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    func CloneRefType(source: RefType, visitFunc: (Node, Node) -> Unit): RefType {
        let target = RefType()
        CopyNodeField(source, target)
        target.ref = cloneReference(source.ref)
        target.leftAnglePos = source.leftAnglePos
        if (let Some(typeArgs) <- source.GetTypeArgumentsOrNone()) {
            for (typeArg in typeArgs) {
                target.typeArguments.add(CloneType(typeArg, visitFunc))
            }
        }
        target.rightAnglePos = source.rightAnglePos
        target.commaPos = source.commaPos
        target.bitAndPos = source.bitAndPos
        target.EnableAttr(Attribute.COMPILER_ADD)
        return target
    }

    private func CloneQualifiedType(source: QualifiedType, visitFunc: (Node, Node) -> Unit): QualifiedType {
        let target = QualifiedType()
        target.baseType = CloneType(source.baseType, visitFunc)
        target.field = cloneSrcIdentifier(source.field)
        target.target = source.target
        if (let Some(typeArgs) <- source.GetTypeArgumentsOrNone()) {
            for (typeArg in typeArgs) {
                target.typeArguments.add(CloneType(typeArg, visitFunc))
            }
        }
        return target
    }

    private func CloneParenType(source: ParenType, visitFunc: (Node, Node) -> Unit): ParenType {
        let target = ParenType()
        target.innerType = CloneType(source.innerType, visitFunc)
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        return target
    }

    private func CloneOptionType(source: OptionType, visitFunc: (Node, Node) -> Unit): OptionType {
        let target = OptionType()
        target.componentType = CloneType(source.componentType, visitFunc)
        target.questNum = source.questNum
        for (pos in source.questVector) { target.questVector.add(pos) }
        target.desugarType = if (let Some(desugarType) <- source.desugarType) {
            CloneRefType(desugarType, visitFunc)
        } else {
            None
        }
        return target
    }

    private func CloneFuncType(source: FuncType, visitFunc: (Node, Node) -> Unit): FuncType {
        let target = FuncType()
        for (paramType in source.paramTypes) {
            target.paramTypes.add(CloneType(paramType, visitFunc))
        }
        target.retType = CloneType(source.retType, visitFunc)
        target.isC = source.isC
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        target.arrowPos = source.arrowPos
        return target
    }

    private func CloneTupleType(source: TupleType, visitFunc: (Node, Node) -> Unit): TupleType {
        let target = TupleType()
        for (fieldType in source.fieldTypes) {
            target.fieldTypes.add(CloneType(fieldType, visitFunc))
        }
        target.leftParenPos = source.leftParenPos
        target.rightParenPos = source.rightParenPos
        for (pos in source.commaPosVector) { target.commaPosVector.add(pos) }
        return target
    }

    private func CloneConstantType(source: ConstantType, visitFunc: (Node, Node) -> Unit): ConstantType {
        let target = ConstantType()
        target.constantExpr = CloneExpr(source.constantExpr, visitFunc)
        target.dollarPos = source.dollarPos
        return target
    }

    private func CloneVArrayType(source: VArrayType, visitFunc: (Node, Node) -> Unit): VArrayType {
        let target = VArrayType()
        target.leftAnglePos = source.leftAnglePos
        target.typeArgument = CloneType(source.typeArgument, visitFunc)
        target.constantType = CloneType(source.constantType, visitFunc)
        target.rightAnglePos = source.rightAnglePos
        return target
    }

    func copyGeneric(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as GenericConstraint)) {
            if (let Some(dst) <- (target as GenericConstraint)) {
                dst.wherePos = src.wherePos
                dst.refType = cloneRefType(src.refType, visitFunc)
                dst.operatorPos = src.operatorPos
                for (pos in src.bitAndPos) { dst.bitAndPos.add(pos) }
                for (ty in src.upperBounds) { if (let Some(cloned) <- (CloneNode(ty, visitFunc) as Type)) { dst.upperBounds.add(cloned) } }
                dst.commaPos = src.commaPos
                dst.isImplicitlyIntroduced = src.isImplicitlyIntroduced
            }
        }
        if (let Some(src) <- (source as Generic)) {
            if (let Some(dst) <- (target as Generic)) {
                dst.leftAnglePos = src.leftAnglePos
                for (param in src.typeParameters) { if (let Some(cloned) <- (CloneNode(param, visitFunc) as GenericParamDecl)) { dst.typeParameters.add(cloned) } }
                dst.rightAnglePos = src.rightAnglePos
                for (constraint in src.genericConstraints) { if (let Some(cloned) <- (CloneNode(constraint, visitFunc) as GenericConstraint)) { dst.genericConstraints.add(cloned) } }
            }
        }
    }

    private static func cloneReference(source: Reference): Reference {
        let target = Reference()
        target.identifier = cloneSrcIdentifier(source.identifier)
        target.target = source.target
        if (let Some(targets) <- source.GetTargetsOrNone()) {
            for (decl in targets) { target.targets.add(decl) }
        }
        return target
    }
}
