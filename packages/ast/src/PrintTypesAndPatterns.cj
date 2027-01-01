package cjcj::ast

import std.collection.*

extend PrintState {
    internal func printTypeOrPattern(node: Node, indent: UInt64): Bool {
        match (node) {
            case ty: RefType => printRefType(ty, indent)
            case ty: ParenType => printParenType(ty, indent)
            case ty: FuncType => printFuncType(ty, indent)
            case ty: TupleType => printTupleType(ty, indent)
            case ty: ThisType => printThisType(ty, indent)
            case ty: PrimitiveType => printPrimitiveType(ty, indent)
            case ty: OptionType => printOptionType(ty, indent)
            case ty: VArrayType => printVArrayType(ty, indent)
            case ty: QualifiedType => printQualifiedType(ty, indent)
            case constraint: GenericConstraint => printGenericConstraint(constraint, indent)
            case generic: Generic => printGenericNode(generic, indent)
            case ty: InvalidType => printInvalidType(ty, indent)
            case p: ConstPattern => printConstPattern(p, indent)
            case p: WildcardPattern => printLine(indent, "WildcardPattern: " + p.ToString())
            case p: VarPattern => printVarPattern(p, indent)
            case p: TuplePattern => printTuplePattern(p, indent)
            case p: TypePattern => printTypePattern(p, indent)
            case p: EnumPattern => printEnumPattern(p, indent)
            case p: ExceptTypePattern => printExceptTypePattern(p, indent)
            case p: CommandTypePattern => printCommandTypePattern(p, indent)
            case p: VarOrEnumPattern => printVarOrEnumPattern(p, indent)
            case p: InvalidPattern => printInvalidPattern(p, indent)
            case _ => return false
        }
        return true
    }

    private func printRefType(typeNode: RefType, indent: UInt64): Unit {
        open(indent, "RefType: " + typeNode.ref.identifier.Val())
        printBasic(typeNode, indent + 1u64)
        printTypeArguments(typeNode.typeArguments, indent + 1u64)
        if (let Some(target) <- typeNode.ref.target) {
            printTarget(indent + 1u64, target, "target")
        }
        printTargets(indent + 1u64, typeNode.ref.targets)
        close(indent)
    }

    internal func printTypeArguments(values: ArrayList<Type>, indent: UInt64): Unit {
        if (values.isEmpty()) {
            printLine(indent, "// no type arguments")
        } else {
            printLine(indent, "typeArguments [")
            for (typeArg in values) {
                PrintAstNode(typeArg, indent + 1u64, "")
            }
            printLine(indent, "]")
        }
    }

    private func printParenType(typeNode: ParenType, indent: UInt64): Unit {
        open(indent, "ParenType")
        printBasic(typeNode, indent + 1u64)
        printOptional(typeNode.innerType, indent + 1u64, "")
        close(indent)
    }

    private func printFuncType(typeNode: FuncType, indent: UInt64): Unit {
        open(indent, "FuncType")
        printBasic(typeNode, indent + 1u64)
        printLine(indent + 1u64, "paramTypes [")
        for (paramType in typeNode.paramTypes) {
            PrintAstNode(paramType, indent + 2u64, "")
        }
        printLine(indent + 1u64, "]")
        printOptional(typeNode.retType, indent + 1u64, "retType")
        printLine(indent + 1u64, "IsCFuncType: " + streamBoolText(typeNode.isC))
        close(indent)
    }

    private func printTupleType(typeNode: TupleType, indent: UInt64): Unit {
        open(indent, "TupleType")
        printBasic(typeNode, indent + 1u64)
        printLine(indent + 1u64, "fieldTypes [")
        for (fieldType in typeNode.fieldTypes) {
            PrintAstNode(fieldType, indent + 2u64, "")
        }
        printLine(indent + 1u64, "]")
        close(indent)
    }

    private func printThisType(typeNode: ThisType, indent: UInt64): Unit {
        open(indent, "ThisType")
        printBasic(typeNode, indent + 1u64)
        close(indent)
    }

    private func printPrimitiveType(typeNode: PrimitiveType, indent: UInt64): Unit {
        open(indent, "PrimitiveType: " + typeNode.str)
        printBasic(typeNode, indent + 1u64)
        close(indent)
    }

    private func printOptionType(typeNode: OptionType, indent: UInt64): Unit {
        open(indent, "OptionType")
        printBasic(typeNode, indent + 1u64)
        printLine(indent + 1u64, "BaseType:")
        printOptional(typeNode.componentType, indent + 2u64, "")
        printLine(indent + 1u64, "QuestNums: ${typeNode.questNum}")
        close(indent)
    }

    private func printVArrayType(typeNode: VArrayType, indent: UInt64): Unit {
        open(indent, "VArrayType")
        printBasic(typeNode, indent + 1u64)
        printLine(indent + 1u64, "typeArguments:")
        printOptional(typeNode.typeArgument, indent + 2u64, "")
        close(indent)
    }

    private func printQualifiedType(typeNode: QualifiedType, indent: UInt64): Unit {
        open(indent, "QualifiedType")
        printBasic(typeNode, indent + 1u64)
        printOptional(typeNode.baseType, indent + 1u64, "baseType")
        printLine(indent + 1u64, "field: " + typeNode.field.Val())
        if (let Some(target) <- typeNode.target) {
            printTarget(indent + 1u64, target, "target")
        }
        close(indent)
    }

    private func printGenericConstraint(generic: GenericConstraint, indent: UInt64): Unit {
        open(indent, "GenericConstraint")
        if (let Some(refType) <- generic.refType) {
            PrintAstNode(refType, indent + 1u64, "")
        }
        printLine(indent + 1u64, "upperBounds {")
        for (upperBound in generic.upperBounds) {
            PrintAstNode(upperBound, indent + 2u64, "")
        }
        printLine(indent + 1u64, "}")
        close(indent)
    }

    private func printGenericNode(generic: Generic, indent: UInt64): Unit {
        open(indent, "Generic")
        printBasic(generic, indent + 1u64)
        printGeneric(generic, indent + 1u64)
        close(indent)
    }

    private func printInvalidType(_: InvalidType, indent: UInt64): Unit {
        printLine(indent, "InvalidType: Need to be fixed!")
    }

    private func printConstPattern(pattern: ConstPattern, indent: UInt64): Unit {
        open(indent, "ConstPattern")
        printOptional(pattern.literal, indent + 1u64, "")
        close(indent)
    }

    private func printTuplePattern(pattern: TuplePattern, indent: UInt64): Unit {
        open(indent, "TuplePattern")
        printLine(indent + 1u64, "patterns [")
        for (subpattern in pattern.patterns) {
            PrintAstNode(subpattern, indent + 1u64, "")
        }
        printLine(indent + 1u64, "]")
        close(indent)
    }

    private func printTypePattern(pattern: TypePattern, indent: UInt64): Unit {
        open(indent, "TypePattern")
        printBasic(pattern, indent + 1u64)
        printOptional(pattern.pattern, indent + 1u64, "pattern")
        printOptional(pattern.typeNode, indent + 1u64, "type")
        if (let Some(desugarVarPattern) <- pattern.desugarVarPattern) {
            PrintAstNode(desugarVarPattern, indent + 1u64, "// desugarVarPattern")
        }
        close(indent)
    }

    private func printVarPattern(pattern: VarPattern, indent: UInt64): Unit {
        let name = if (let Some(varDecl) <- pattern.varDecl) { varDecl.identifier.Val() } else { "" }
        open(indent, "VarPattern: " + name)
        printBasic(pattern, indent + 1u64)
        if (let Some(varDecl) <- pattern.varDecl) {
            PrintAstNode(varDecl, indent + 1u64, "varDecl")
        }
        close(indent)
    }

    private func printEnumPattern(pattern: EnumPattern, indent: UInt64): Unit {
        open(indent, "EnumPattern")
        printOptional(pattern.constructor, indent + 1u64, "")
        for (subpattern in pattern.patterns) {
            PrintAstNode(subpattern, indent + 1u64, "")
        }
        close(indent)
    }

    private func printExceptTypePattern(pattern: ExceptTypePattern, indent: UInt64): Unit {
        open(indent, "ExceptTypePattern")
        printOptional(pattern.pattern, indent + 1u64, "")
        for (typeNode in pattern.types) {
            PrintAstNode(typeNode, indent + 1u64, "")
        }
        close(indent)
    }

    private func printVarOrEnumPattern(pattern: VarOrEnumPattern, indent: UInt64): Unit {
        open(indent, "VarOrEnumPattern")
        printLine(indent + 1u64, pattern.identifier.Val())
        if (let Some(subpattern) <- pattern.pattern) {
            open(indent + 1u64, "Subpatterns")
            PrintAstNode(subpattern, indent + 2u64, "")
            close(indent + 1u64)
        }
        close(indent)
    }

    private func printCommandTypePattern(pattern: CommandTypePattern, indent: UInt64): Unit {
        printOptional(pattern.pattern, indent + 1u64, "")
        for (typeNode in pattern.types) {
            PrintAstNode(typeNode, indent + 1u64, "")
        }
    }

    private func printInvalidPattern(pattern: InvalidPattern, indent: UInt64): Unit {
        open(indent, "InvalidPattern: Need to be fixed!")
        printBasic(pattern, indent + 1u64)
        close(indent)
    }
}
