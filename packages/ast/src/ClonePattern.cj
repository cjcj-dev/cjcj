package cjcj::ast

extend ASTCloner {
    func ClonePattern(node: Option<Pattern>, visitFunc: (Node, Node) -> Unit): Option<Pattern> {
        if (let Some(value) <- node) {
            return ClonePattern(value, visitFunc)
        }
        return None
    }

    func ClonePattern(source: Pattern, visitFunc: (Node, Node) -> Unit): Pattern {
        let target: Pattern = match (source) {
            case _: ConstPattern => ConstPattern()
            case _: WildcardPattern => WildcardPattern()
            case _: VarPattern => VarPattern()
            case _: TuplePattern => TuplePattern()
            case _: TypePattern => TypePattern()
            case _: EnumPattern => EnumPattern()
            case _: ExceptTypePattern => ExceptTypePattern()
            case _: CommandTypePattern => CommandTypePattern()
            case pattern: VarOrEnumPattern => VarOrEnumPattern(pattern.identifier)
            case _: InvalidPattern => InvalidPattern(source.begin)
            case _ => InvalidPattern()
        }
        CopyNodeField(source, target)
        copyCommon(source, target, visitFunc)
        copySpecific(source, target, visitFunc)
        target.EnableAttr(Attribute.COMPILER_ADD)
        visitFunc(source, target)
        return target
    }

    func copyPattern(source: Node, target: Node, visitFunc: (Node, Node) -> Unit): Unit {
        if (let Some(src) <- (source as ConstPattern)) {
            if (let Some(dst) <- (target as ConstPattern)) {
                dst.literal = CloneExpr(src.literal, visitFunc)
                dst.operatorCallExpr = if (let Some(call) <- src.operatorCallExpr) { CloneNode(call, visitFunc) as CallExpr } else { None }
            }
        }
        if (let Some(src) <- (source as VarPattern)) {
            if (let Some(dst) <- (target as VarPattern)) {
                dst.varDecl = if (let Some(decl) <- src.varDecl) { CloneNode(decl, visitFunc) as VarDecl } else { None }
                dst.desugarExpr = CloneExpr(src.desugarExpr, visitFunc)
            }
        }
        if (let Some(src) <- (source as TuplePattern)) {
            if (let Some(dst) <- (target as TuplePattern)) {
                dst.leftBracePos = src.leftBracePos
                for (pattern in src.patterns) { if (let Some(cloned) <- (CloneNode(pattern, visitFunc) as Pattern)) { dst.patterns.add(cloned) } }
                for (pos in src.commaPosVector) { dst.commaPosVector.add(pos) }
                dst.rightBracePos = src.rightBracePos
            }
        }
        if (let Some(src) <- (source as TypePattern)) {
            if (let Some(dst) <- (target as TypePattern)) {
                dst.pattern = clonePattern(src.pattern, visitFunc)
                dst.colonPos = src.colonPos
                dst.typeNode = cloneType(src.typeNode, visitFunc)
                dst.desugarExpr = CloneExpr(src.desugarExpr, visitFunc)
                dst.desugarVarPattern = if (let Some(pattern) <- src.desugarVarPattern) { CloneNode(pattern, visitFunc) as VarPattern } else { None }
                dst.needRuntimeTypeCheck = src.needRuntimeTypeCheck
                dst.matchBeforeRuntime = src.matchBeforeRuntime
            }
        }
        if (let Some(src) <- (source as EnumPattern)) {
            if (let Some(dst) <- (target as EnumPattern)) {
                dst.constructor = CloneExpr(src.constructor, visitFunc)
                for (pattern in src.patterns) { if (let Some(cloned) <- (CloneNode(pattern, visitFunc) as Pattern)) { dst.patterns.add(cloned) } }
                dst.leftParenPos = src.leftParenPos
                for (pos in src.commaPosVector) { dst.commaPosVector.add(pos) }
                dst.rightParenPos = src.rightParenPos
            }
        }
        if (let Some(src) <- (source as VarOrEnumPattern)) {
            if (let Some(dst) <- (target as VarOrEnumPattern)) {
                dst.identifier = cloneSrcIdentifier(src.identifier)
                dst.pattern = clonePattern(src.pattern, visitFunc)
            }
        }
        if (let Some(src) <- (source as ExceptTypePattern)) {
            if (let Some(dst) <- (target as ExceptTypePattern)) {
                dst.pattern = clonePattern(src.pattern, visitFunc)
                dst.patternPos = src.patternPos
                dst.colonPos = src.colonPos
                for (ty in src.types) { if (let Some(cloned) <- (CloneNode(ty, visitFunc) as Type)) { dst.types.add(cloned) } }
                for (pos in src.bitOrPosVector) { dst.bitOrPosVector.add(pos) }
            }
        }
        if (let Some(src) <- (source as CommandTypePattern)) {
            if (let Some(dst) <- (target as CommandTypePattern)) {
                dst.pattern = clonePattern(src.pattern, visitFunc)
                dst.patternPos = src.patternPos
                dst.colonPos = src.colonPos
                for (ty in src.types) { if (let Some(cloned) <- (CloneNode(ty, visitFunc) as Type)) { dst.types.add(cloned) } }
                for (pos in src.bitOrPosVector) { dst.bitOrPosVector.add(pos) }
            }
        }
    }
}
