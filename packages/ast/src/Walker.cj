package cjcj::ast

import cjcj::utils.CJC_ASSERT
import std.sync.AtomicUInt32
import std.collection.{ArrayList, ConcurrentModificationException, HashSet}

// C++ Walker.h:32-37 represents VisitAction as `enum class : uint8_t`. A Cangjie enum is a
// managed tagged object even when none of its constructors has a payload, so returning an enum
// constructor from every node visit allocates. The Walker callback ABI also boxes struct returns;
// keep the same four UInt8 values in shared immutable objects so neither return path allocates.
public class VisitAction <: Equatable<VisitAction> {
    private let value: UInt8

    private init(value: UInt8) {
        this.value = value
    }

    public static let WALK_CHILDREN: VisitAction = VisitAction(0u8)
    public static let SKIP_CHILDREN: VisitAction = VisitAction(1u8)
    public static let STOP_NOW: VisitAction = VisitAction(2u8)
    public static let KEEP_DECISION: VisitAction = VisitAction(3u8)

    public operator func ==(right: VisitAction): Bool {
        return value == right.value
    }

    public operator func !=(right: VisitAction): Bool {
        return !(this == right)
    }

    public func isWalkChildren(): Bool { return value == 0u8 }
    public func isSkipChildren(): Bool { return value == 1u8 }
    public func isStopNow(): Bool { return value == 2u8 }
    public func isKeepDecision(): Bool { return value == 3u8 }
}

private let nextWalkerID = AtomicUInt32(1u32)

public func GetNextWalkerID(): UInt32 {
    var out = nextWalkerID.fetchAdd(1u32)
    while (out == 0u32) {
        out = nextWalkerID.fetchAdd(1u32)
    }
    return out
}

public class Walker {
    // Indexed replacement for the ArrayList iterator used by for-in. Like ArrayListIterator.next(), it
    // fails fast with ConcurrentModificationException once the list being walked changes size, on every
    // step including the final one that ends the loop. It does not see a change that keeps the size
    // (for example remove followed by add); the iterator's myVersion is not reachable from here.
    private static func wkHasNext<T>(xs: ArrayList<T>, n: Int64, i: Int64): Bool {
        if (xs.size != n) {
            throw ConcurrentModificationException()
        }
        return i < n
    }

    private var root: Option<Node> = None
    private var id: UInt32 = 0u32
    private var visitPre: Option<(Node) -> VisitAction> = None
    private var visitPost: Option<(Node) -> VisitAction> = None
    private var walkExprDesugar: Bool = true
    private let useLocalVisited: Bool
    private var inWalk: Bool = false
    private var hasActiveBodyResults: Bool = false
    private var activeBodyResultsSnapshot: Option<BodyTypeckResults> = None
    private var parallelForeignVisits: Option<HashSet<Int64>> = None
    private var localVisited: Option<HashSet<Int64>> = None

    public init(node: Node, visitPre!: Option<(Node) -> VisitAction> = None,
        visitPost!: Option<(Node) -> VisitAction> = None, walkExprDesugar!: Bool = true,
        localVisits!: Bool = false) {
        useLocalVisited = localVisits
        if (localVisits) { localVisited = Some(HashSet<Int64>()) }
        root = node
        id = GetNextWalkerID()
        this.visitPre = visitPre
        this.visitPost = visitPost
        this.walkExprDesugar = walkExprDesugar
    }

    public init(node: Node, walkerID: UInt32, visitPre!: Option<(Node) -> VisitAction> = None,
        visitPost!: Option<(Node) -> VisitAction> = None, walkExprDesugar!: Bool = true) {
        useLocalVisited = false
        root = node
        id = walkerID
        this.visitPre = visitPre
        this.visitPost = visitPost
        this.walkExprDesugar = walkExprDesugar
    }

    private func beginWalkScope(): Unit {
        inWalk = true
        activeBodyResultsSnapshot = if (useLocalVisited) { None } else { CurrentBodyResults() }
        hasActiveBodyResults = activeBodyResultsSnapshot.isSome()
    }

    private func endWalkScope(): Unit {
        inWalk = false
        hasActiveBodyResults = false
        activeBodyResultsSnapshot = None
    }

    public func Walk(): VisitAction {
        if (let Some(node) <- root) {
            if (!inWalk) {
                beginWalkScope()
                try {
                    return walkNodeActive(node)
                } finally {
                    endWalkScope()
                }
            }
            return walkNodeActive(node)
        }
        return VisitAction.WALK_CHILDREN
    }

    public func WalkNode(curNode: Node): VisitAction {
        if (!inWalk) {
            beginWalkScope()
            try {
                return walkNodeActive(curNode)
            } finally {
                endWalkScope()
            }
        }
        return walkNodeActive(curNode)
    }

    // Returns true when curNode should be visited (and marks it visited); false if already visited.
    private func tryMarkVisited(curNode: Node): Bool {
        // Mirrors C++ Walker.cpp:44 `curNode->astKind != ASTKind::MODIFIER` using the stored
        // primitive UInt8 ordinal (`ASTKindIndex(ASTKind.MODIFIER) == 1`) without loading the
        // boxed enum reference on every node visit.
        let isModifier = curNode.astKindIndex == 1u8
        if (!useLocalVisited && !hasActiveBodyResults) {
            if (!isModifier && curNode.visitedByWalkerID == id) { return false }
            curNode.visitedByWalkerID = id
            return true
        }
        if (useLocalVisited) {
            // Concurrent read-only walkers must not publish marks into their shared input.
            return isModifier || localVisited.getOrThrow().add(curNode.objectId)
        }
        if (let Some(results) <- activeBodyResultsSnapshot) {
            if (!isModifier) {
                let offset = results.Offset(curNode)
                if (offset >= 0) {
                    return results.MarkVisited(offset, id)
                }
                if (results.IsFresh(curNode)) {
                    if (curNode.visitedByWalkerID == id) { return false }
                    curNode.visitedByWalkerID = id
                    return true
                }
                if (let Some(visited) <- parallelForeignVisits) { return visited.add(curNode.objectId) }
                let visited = HashSet<Int64>()
                parallelForeignVisits = visited
                return visited.add(curNode.objectId)
            }
        }
        return true
    }

    private func walkNodeActive(curNode: Node): VisitAction {
        if (!tryMarkVisited(curNode)) { return VisitAction.WALK_CHILDREN }

        var action = VisitAction.WALK_CHILDREN
        if (let Some(pre) <- visitPre) {
            action = pre(curNode)
        }
        if (action.isStopNow()) {
            return action
        }
        if (action.isWalkChildren()) {
            if (walkChildrenStopped(curNode)) {
                return VisitAction.STOP_NOW
            }
        }
        if (let Some(post) <- visitPost) {
            let postAction = post(curNode)
            if (postAction.isStopNow()) {
                return postAction
            }
            if (!postAction.isKeepDecision()) {
                action = postAction
            }
        }
        CJC_ASSERT(!action.isKeepDecision())
        return action
    }

    // Internal child-walk step returning unboxed Bool (`true` iff STOP_NOW) so child recursion
    // avoids loading global VisitAction heap singletons + ZGC barriers on every AST edge.
    private func walkChild(curNode: Node): Bool {
        if (!tryMarkVisited(curNode)) { return false }

        var walkKids = true
        var keepDecision = false
        if (let Some(pre) <- visitPre) {
            let action = pre(curNode)
            if (action.isStopNow()) {
                return true
            }
            walkKids = action.isWalkChildren()
            keepDecision = action.isKeepDecision()
        }
        if (walkKids && walkChildrenStopped(curNode)) {
            return true
        }
        if (let Some(post) <- visitPost) {
            let postAction = post(curNode)
            if (postAction.isStopNow()) {
                return true
            }
            if (!postAction.isKeepDecision()) {
                keepDecision = false
            }
        }
        CJC_ASSERT(!keepDecision)
        return false
    }

    private func walkOptional<T>(node: Option<T>): Bool where T <: Node {
        let child = node ?? return false
        return walkChild(child)
    }

    private func walkOptionalList<T>(list: Option<ArrayList<T>>): Bool where T <: Node {
        let nodes = list ?? return false
        return walkList(nodes)
    }

    private func walkList<T>(nodes: ArrayList<T>): Bool where T <: Node {
        let size = nodes.size
        var index = 0
        while (wkHasNext(nodes, size, index)) {
            if (walkChild(nodes[index])) { return true }
            index++
        }
        return false
    }

    private func walkMacroInvocation(invocation: MacroInvocation): Bool {
        if (let Some(decl) <- invocation.decl) {
            return walkChild(decl)
        }
        return false
    }

    public func WalkChildren(curNode: Node): VisitAction {
        let stopped = if (!inWalk) {
            beginWalkScope()
            try {
                walkChildrenStopped(curNode)
            } finally {
                endWalkScope()
            }
        } else {
            walkChildrenStopped(curNode)
        }
        return if (stopped) { VisitAction.STOP_NOW } else { VisitAction.WALK_CHILDREN }
    }

    private func walkChildrenStopped(curNode: Node): Bool {
        // Base-class child walks mirror the leading Is<Expr>/Is<Decl> handling in C++ Walker.cpp:60-75,
        // gated on the stored primitive `nodeFamily` byte (1 = Expr, 2 = Decl) so non-Expr/non-Decl
        // nodes skip both runtime subtype checks and Decl nodes skip the Expr check.
        var hasWalkedDesugar = false
        let family = curNode.nodeFamily
        if (family == 1u8) {
            if (walkExprDesugar && (let Some(expr) <- (curNode as Expr))) {
                if (let Some(desugar) <- expr.desugarExpr) {
                    if (walkChild(desugar)) { return true }
                    hasWalkedDesugar = true
                }
            }
        } else if (family == 2u8) {
            if (let Some(decl) <- (curNode as Decl)) {
                if (walkOptionalList(decl.GetAnnotationsOrNone())) { return true }
                if (walkOptional(decl.annotationsArray)) { return true }
            }
        }

        // Per-kind child walks. Dispatch on the stored UInt8 `astKindIndex` (an O(1) jump without
        // loading the boxed ASTKind enum reference), faithfully mirroring C++ `switch (curNode->astKind)`
        // in Walker.cpp:76-1204.
        return WalkChildrenByKind(curNode, hasWalkedDesugar)
    }

    // Keep every kind in its own method. The backend gives each arm's temporaries separate stack slots, so one
    // method holding all of them reserved about 17 KB for every nesting level of the walk, even for leaf kinds.
    private func WalkChildrenByKind(curNode: Node, hasWalkedDesugar: Bool): Bool {
        match (curNode.astKindIndex) {
            case 110u8 => walkFeaturesSetChildren(curNode)          // ASTKind.FEATURES_SET
            case 111u8 => walkFeaturesDirectiveChildren(curNode)    // ASTKind.FEATURES_DIRECTIVE
            case 105u8 => walkImportContentChildren(curNode)        // ASTKind.IMPORT_CONTENT
            case 106u8 => walkImportSpecChildren(curNode)           // ASTKind.IMPORT_SPEC
            case 107u8 => walkPackageSpecChildren(curNode)          // ASTKind.PACKAGE_SPEC
            case 108u8 => walkPackageChildren(curNode)              // ASTKind.PACKAGE
            case 112u8 => walkFileChildren(curNode)                 // ASTKind.FILE
            case 10u8 => walkEnumDeclChildren(curNode)              // ASTKind.ENUM_DECL
            case 12u8 => walkTypeAliasDeclChildren(curNode)         // ASTKind.TYPE_ALIAS_DECL
            case 99u8 => walkFuncParamListChildren(curNode)         // ASTKind.FUNC_PARAM_LIST
            case 100u8 => walkFuncBodyChildren(curNode)             // ASTKind.FUNC_BODY
            case 18u8 => walkFuncParamChildren(curNode)             // ASTKind.FUNC_PARAM
            case 4u8 => walkFuncDeclChildren(curNode)               // ASTKind.FUNC_DECL
            case 5u8 => walkMacroDeclChildren(curNode)              // ASTKind.MACRO_DECL
            case 3u8 => walkMainDeclChildren(curNode)               // ASTKind.MAIN_DECL
            case 13u8 => walkPrimaryCtorDeclChildren(curNode)       // ASTKind.PRIMARY_CTOR_DECL
            case 16u8 => walkPropDeclChildren(curNode)              // ASTKind.PROP_DECL
            case 19u8 => walkVarWithPatternDeclChildren(curNode)    // ASTKind.VAR_WITH_PATTERN_DECL
            case 15u8 => walkVarDeclChildren(curNode)               // ASTKind.VAR_DECL
            case 102u8 => walkClassBodyChildren(curNode)            // ASTKind.CLASS_BODY
            case 101u8 => walkStructBodyChildren(curNode)           // ASTKind.STRUCT_BODY
            case 103u8 => walkInterfaceBodyChildren(curNode)        // ASTKind.INTERFACE_BODY
            case 7u8 => walkClassDeclChildren(curNode)              // ASTKind.CLASS_DECL
            case 11u8 => walkStructDeclChildren(curNode)            // ASTKind.STRUCT_DECL
            case 8u8 => walkInterfaceDeclChildren(curNode)          // ASTKind.INTERFACE_DECL
            case 9u8 => walkExtendDeclChildren(curNode)             // ASTKind.EXTEND_DECL
            case 73u8 => walkBlockChildren(curNode)                 // ASTKind.BLOCK
            case 74u8 => walkIfExprChildren(curNode)                // ASTKind.IF_EXPR
            case 75u8 => walkLetPatternDestructorChildren(curNode)  // ASTKind.LET_PATTERN_DESTRUCTOR
            case 77u8 => walkQuoteExprChildren(curNode)             // ASTKind.QUOTE_EXPR
            case 96u8 => walkMatchCaseChildren(curNode)             // ASTKind.MATCH_CASE
            case 97u8 => walkMatchCaseOtherChildren(curNode)        // ASTKind.MATCH_CASE_OTHER
            case 72u8 => walkMatchExprChildren(curNode)             // ASTKind.MATCH_EXPR
            case 78u8 => walkTryExprChildren(curNode, hasWalkedDesugar) // ASTKind.TRY_EXPR
            case 114u8 => walkExclaveExprChildren(curNode)          // ASTKind.EXCLAVE_EXPR
            case 115u8 => walkInlineAsmExprChildren(curNode)        // ASTKind.INLINE_ASM_EXPR
            case 116u8 => walkGlobalAsmDeclChildren(curNode)        // ASTKind.GLOBAL_ASM_DECL
            case 86u8 => walkThrowExprChildren(curNode)             // ASTKind.THROW_EXPR
            case 87u8 => walkPerformExprChildren(curNode)           // ASTKind.PERFORM_EXPR
            case 88u8 => walkResumeExprChildren(curNode)            // ASTKind.RESUME_EXPR
            case 56u8 => walkReturnExprChildren(curNode, hasWalkedDesugar) // ASTKind.RETURN_EXPR
            case 83u8 => walkForInExprChildren(curNode)             // ASTKind.FOR_IN_EXPR
            case 79u8 => walkWhileExprChildren(curNode)             // ASTKind.WHILE_EXPR
            case 84u8 => walkDoWhileExprChildren(curNode)           // ASTKind.DO_WHILE_EXPR
            case 60u8 => walkAssignExprChildren(curNode, hasWalkedDesugar) // ASTKind.ASSIGN_EXPR
            case 63u8 => walkIncOrDecExprChildren(curNode)          // ASTKind.INC_OR_DEC_EXPR
            case 61u8 => walkUnaryExprChildren(curNode, hasWalkedDesugar)  // ASTKind.UNARY_EXPR
            case 62u8 => walkBinaryExprChildren(curNode, hasWalkedDesugar) // ASTKind.BINARY_EXPR
            case 65u8 => walkIsExprChildren(curNode)                // ASTKind.IS_EXPR
            case 66u8 => walkAsExprChildren(curNode)                // ASTKind.AS_EXPR
            case 14u8 => walkBuiltinDeclChildren(curNode)           // ASTKind.BUILTIN_DECL
            case 67u8 => walkRangeExprChildren(curNode)             // ASTKind.RANGE_EXPR
            case 64u8 => walkSubscriptExprChildren(curNode, hasWalkedDesugar) // ASTKind.SUBSCRIPT_EXPR
            case 58u8 => walkInterpolationExprChildren(curNode)     // ASTKind.INTERPOLATION_EXPR
            case 59u8 => walkStrInterpolationExprChildren(curNode)  // ASTKind.STR_INTERPOLATION_EXPR
            case 57u8 => walkLitConstExprChildren(curNode, hasWalkedDesugar) // ASTKind.LIT_CONST_EXPR
            case 98u8 => walkFuncArgChildren(curNode)               // ASTKind.FUNC_ARG
            case 49u8 => walkCallExprChildren(curNode, hasWalkedDesugar) // ASTKind.CALL_EXPR
            case 51u8 => walkMemberAccessChildren(curNode)          // ASTKind.MEMBER_ACCESS
            case 52u8 => walkRefExprChildren(curNode, hasWalkedDesugar) // ASTKind.REF_EXPR
            case 50u8 => walkParenExprChildren(curNode)             // ASTKind.PAREN_EXPR
            case 81u8 => walkLambdaExprChildren(curNode)            // ASTKind.LAMBDA_EXPR
            case 92u8 => walkIfAvailableExprChildren(curNode)       // ASTKind.IF_AVAILABLE_EXPR
            case 82u8 => walkTrailClosureExprChildren(curNode)      // ASTKind.TRAIL_CLOSURE_EXPR
            case 53u8 => walkOptionalExprChildren(curNode)          // ASTKind.OPTIONAL_EXPR
            case 54u8 => walkOptionalChainExprChildren(curNode, hasWalkedDesugar) // ASTKind.OPTIONAL_CHAIN_EXPR
            case 68u8 => walkArrayLitChildren(curNode)              // ASTKind.ARRAY_LIT
            case 69u8 => walkArrayExprChildren(curNode)             // ASTKind.ARRAY_EXPR
            case 70u8 => walkPointerExprChildren(curNode)           // ASTKind.POINTER_EXPR
            case 71u8 => walkTupleLitChildren(curNode)              // ASTKind.TUPLE_LIT
            case 85u8 => walkTypeConvExprChildren(curNode)          // ASTKind.TYPE_CONV_EXPR
            case 89u8 => walkSpawnExprChildren(curNode)             // ASTKind.SPAWN_EXPR
            case 90u8 => walkSynchronizedExprChildren(curNode, hasWalkedDesugar) // ASTKind.SYNCHRONIZED_EXPR
            case 36u8 => walkRefTypeChildren(curNode)               // ASTKind.REF_TYPE
            case 42u8 => walkParenTypeChildren(curNode)             // ASTKind.PAREN_TYPE
            case 37u8 => walkQualifiedTypeChildren(curNode)         // ASTKind.QUALIFIED_TYPE
            case 38u8 => walkOptionTypeChildren(curNode)            // ASTKind.OPTION_TYPE
            case 39u8 => walkConstantTypeChildren(curNode)          // ASTKind.CONSTANT_TYPE
            case 40u8 => walkVarrayTypeChildren(curNode)            // ASTKind.VARRAY_TYPE
            case 43u8 => walkFuncTypeChildren(curNode)              // ASTKind.FUNC_TYPE
            case 44u8 => walkTupleTypeChildren(curNode)             // ASTKind.TUPLE_TYPE
            case 94u8 => walkGenericChildren(curNode)               // ASTKind.GENERIC
            case 95u8 => walkGenericConstraintChildren(curNode)     // ASTKind.GENERIC_CONSTRAINT
            case 26u8 => walkConstPatternChildren(curNode)          // ASTKind.CONST_PATTERN
            case 25u8 => walkVarPatternChildren(curNode)            // ASTKind.VAR_PATTERN
            case 27u8 => walkTuplePatternChildren(curNode)          // ASTKind.TUPLE_PATTERN
            case 30u8 => walkTypePatternChildren(curNode)           // ASTKind.TYPE_PATTERN
            case 28u8 => walkEnumPatternChildren(curNode)           // ASTKind.ENUM_PATTERN
            case 29u8 => walkVarOrEnumPatternChildren(curNode)      // ASTKind.VAR_OR_ENUM_PATTERN
            case 31u8 => walkExceptTypePatternChildren(curNode)     // ASTKind.EXCEPT_TYPE_PATTERN
            case 32u8 => walkCommandTypePatternChildren(curNode)    // ASTKind.COMMAND_TYPE_PATTERN
            case 0u8 => walkAnnotationChildren(curNode)             // ASTKind.ANNOTATION
            case 91u8 => walkMacroExpandExprChildren(curNode)       // ASTKind.MACRO_EXPAND_EXPR
            case 22u8 => walkMacroExpandDeclChildren(curNode)       // ASTKind.MACRO_EXPAND_DECL
            case 17u8 => walkMacroExpandParamChildren(curNode)      // ASTKind.MACRO_EXPAND_PARAM
            case _ => false
        }
    }

    private func walkFeaturesSetChildren(curNode: Node): Bool {
        if (let Some(featureSet) <- (curNode as FeaturesSet)) {
            if (walkList(featureSet.content)) { return true }
        }
        return false
    }

    private func walkFeaturesDirectiveChildren(curNode: Node): Bool {
        if (let Some(features) <- (curNode as FeaturesDirective)) {
            if (walkList(features.annotations)) { return true }
            if (walkOptional(features.featuresSet)) { return true }
        }
        return false
    }

    private func walkImportContentChildren(curNode: Node): Bool {
        if (let Some(content) <- (curNode as ImportContent)) {
            if (walkList(content.items)) { return true }
        }
        return false
    }

    private func walkImportSpecChildren(curNode: Node): Bool {
        if (let Some(importSpec) <- (curNode as ImportSpec)) {
            if (walkOptional(importSpec.modifier)) { return true }
            if (walkChild(importSpec.content)) { return true }
            if (walkList(importSpec.annotations)) { return true }
        }
        return false
    }

    private func walkPackageSpecChildren(curNode: Node): Bool {
        if (let Some(packageSpec) <- (curNode as PackageSpec)) {
            if (walkOptional(packageSpec.modifier)) { return true }
        }
        return false
    }

    private func walkPackageChildren(curNode: Node): Bool {
        if (let Some(pkg) <- (curNode as Package)) {
            if (walkList(pkg.genericInstantiatedDecls)) { return true }
            if (walkList(pkg.files)) { return true }
            if (walkList(pkg.srcImportedNonGenericDecls)) { return true }
        }
        return false
    }

    private func walkFileChildren(curNode: Node): Bool {
        if (let Some(file) <- (curNode as File)) {
            if (walkOptional(file.feature)) { return true }
            if (walkOptional(file.packageSpec)) { return true }
            if (walkList(file.imports)) { return true }
            if (walkList(file.exportedInternalDecls)) { return true }
            if (walkList(file.decls)) { return true }
        }
        return false
    }

    private func walkEnumDeclChildren(curNode: Node): Bool {
        if (let Some(enumDecl) <- (curNode as EnumDecl)) {
            if (walkOptional(enumDecl.generic)) { return true }
            if (walkList(enumDecl.inheritedTypes)) { return true }
            if (walkList(enumDecl.constructors)) { return true }
            if (walkList(enumDecl.members)) { return true }
        }
        return false
    }

    private func walkTypeAliasDeclChildren(curNode: Node): Bool {
        if (let Some(typeAlias) <- (curNode as TypeAliasDecl)) {
            if (walkOptional(typeAlias.generic)) { return true }
            if (walkOptional(typeAlias.typeNode)) { return true }
        }
        return false
    }

    private func walkFuncParamListChildren(curNode: Node): Bool {
        if (let Some(paramList) <- (curNode as FuncParamList)) {
            if (walkList(paramList.params)) { return true }
        }
        return false
    }

    private func walkFuncBodyChildren(curNode: Node): Bool {
        if (let Some(funcBody) <- (curNode as FuncBody)) {
            if (walkOptional(funcBody.generic)) { return true }
            if (walkList(funcBody.paramLists)) { return true }
            if (walkOptional(funcBody.retType)) { return true }
            if (walkOptional(funcBody.body)) { return true }
        }
        return false
    }

    private func walkFuncParamChildren(curNode: Node): Bool {
        if (let Some(funcParam) <- (curNode as FuncParam)) {
            if (walkOptional(funcParam.typeNode)) { return true }
            if (walkOptional(funcParam.assignment)) { return true }
            if (walkOptional(funcParam.desugarDecl)) { return true }
        }
        return false
    }

    private func walkFuncDeclChildren(curNode: Node): Bool {
        if (let Some(funcDecl) <- (curNode as FuncDecl)) {
            if (walkOptionalList(funcDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(funcDecl.funcBody)) { return true }
        }
        return false
    }

    private func walkMacroDeclChildren(curNode: Node): Bool {
        if (let Some(macroDecl) <- (curNode as MacroDecl)) {
            if (walkOptionalList(macroDecl.GetModifiersOrNone())) { return true }
            if (let Some(decl) <- macroDecl.desugarDecl) { return walkChild(decl) }
            return walkOptional(macroDecl.funcBody)
        }
        return false
    }

    private func walkMainDeclChildren(curNode: Node): Bool {
        if (let Some(mainDecl) <- (curNode as MainDecl)) {
            if (let Some(decl) <- mainDecl.desugarDecl) { return walkChild(decl) }
            return walkOptional(mainDecl.funcBody)
        }
        return false
    }

    private func walkPrimaryCtorDeclChildren(curNode: Node): Bool {
        if (let Some(primaryCtor) <- (curNode as PrimaryCtorDecl)) {
            if (walkOptionalList(primaryCtor.GetModifiersOrNone())) { return true }
            if (walkOptional(primaryCtor.funcBody)) { return true }
        }
        return false
    }

    private func walkPropDeclChildren(curNode: Node): Bool {
        if (let Some(propDecl) <- (curNode as PropDecl)) {
            if (walkOptionalList(propDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(propDecl.typeNode)) { return true }
            if (walkList(propDecl.getters)) { return true }
            if (walkList(propDecl.setters)) { return true }
        }
        return false
    }

    private func walkVarWithPatternDeclChildren(curNode: Node): Bool {
        if (let Some(varWithPattern) <- (curNode as VarWithPatternDecl)) {
            if (walkOptional(varWithPattern.irrefutablePattern)) { return true }
            if (walkOptional(varWithPattern.typeNode)) { return true }
            if (walkOptional(varWithPattern.initializer)) { return true }
        }
        return false
    }

    private func walkVarDeclChildren(curNode: Node): Bool {
        if (let Some(varDecl) <- (curNode as VarDecl)) {
            if (walkOptionalList(varDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(varDecl.typeNode)) { return true }
            if (walkOptional(varDecl.initializer)) { return true }
        }
        return false
    }

    private func walkClassBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as ClassBody)) {
            return walkList(body.decls)
        }
        return false
    }

    private func walkStructBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as StructBody)) {
            return walkList(body.decls)
        }
        return false
    }

    private func walkInterfaceBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as InterfaceBody)) {
            return walkList(body.decls)
        }
        return false
    }

    private func walkClassDeclChildren(curNode: Node): Bool {
        if (let Some(classDecl) <- (curNode as ClassDecl)) {
            if (walkOptionalList(classDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(classDecl.generic)) { return true }
            if (walkList(classDecl.inheritedTypes)) { return true }
            if (walkOptional(classDecl.body)) { return true }
        }
        return false
    }

    private func walkStructDeclChildren(curNode: Node): Bool {
        if (let Some(structDecl) <- (curNode as StructDecl)) {
            if (walkOptionalList(structDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(structDecl.generic)) { return true }
            if (walkList(structDecl.inheritedTypes)) { return true }
            if (walkOptional(structDecl.body)) { return true }
        }
        return false
    }

    private func walkInterfaceDeclChildren(curNode: Node): Bool {
        if (let Some(interfaceDecl) <- (curNode as InterfaceDecl)) {
            if (walkOptionalList(interfaceDecl.GetModifiersOrNone())) { return true }
            if (walkOptional(interfaceDecl.generic)) { return true }
            if (walkList(interfaceDecl.inheritedTypes)) { return true }
            if (walkOptional(interfaceDecl.body)) { return true }
        }
        return false
    }

    private func walkExtendDeclChildren(curNode: Node): Bool {
        if (let Some(extendDecl) <- (curNode as ExtendDecl)) {
            if (walkOptional(extendDecl.extendedType)) { return true }
            if (walkList(extendDecl.inheritedTypes)) { return true }
            if (walkOptional(extendDecl.generic)) { return true }
            if (walkList(extendDecl.members)) { return true }
        }
        return false
    }

    private func walkBlockChildren(curNode: Node): Bool {
        if (let Some(block) <- (curNode as Block)) {
            if (walkList(block.body)) { return true }
        }
        return false
    }

    private func walkIfExprChildren(curNode: Node): Bool {
        if (let Some(ifExpr) <- (curNode as IfExpr)) {
            if (walkOptional(ifExpr.condExpr)) { return true }
            if (walkOptional(ifExpr.thenBody)) { return true }
            if (ifExpr.hasElse) {
                if (walkOptional(ifExpr.elseBody)) { return true }
            }
        }
        return false
    }

    private func walkLetPatternDestructorChildren(curNode: Node): Bool {
        if (let Some(letPattern) <- (curNode as LetPatternDestructor)) {
            if (walkList(letPattern.patterns)) { return true }
            if (walkOptional(letPattern.initializer)) { return true }
        }
        return false
    }

    private func walkQuoteExprChildren(curNode: Node): Bool {
        if (let Some(quoteExpr) <- (curNode as QuoteExpr)) {
            if (walkList(quoteExpr.exprs)) { return true }
        }
        return false
    }

    private func walkMatchCaseChildren(curNode: Node): Bool {
        if (let Some(matchCase) <- (curNode as MatchCase)) {
            if (walkList(matchCase.patterns)) { return true }
            if (walkOptional(matchCase.patternGuard)) { return true }
            if (walkOptional(matchCase.exprOrDecls)) { return true }
        }
        return false
    }

    private func walkMatchCaseOtherChildren(curNode: Node): Bool {
        if (let Some(other) <- (curNode as MatchCaseOther)) {
            if (walkOptional(other.matchExpr)) { return true }
            if (walkOptional(other.exprOrDecls)) { return true }
        }
        return false
    }

    private func walkMatchExprChildren(curNode: Node): Bool {
        if (let Some(matchExpr) <- (curNode as MatchExpr)) {
            if (matchExpr.matchMode) {
                if (walkOptional(matchExpr.selector)) { return true }
                if (walkList(matchExpr.matchCases)) { return true }
            } else {
                if (walkList(matchExpr.matchCaseOthers)) { return true }
            }
        }
        return false
    }

    private func walkTryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(tryExpr) <- (curNode as TryExpr)) {
            if (walkList(tryExpr.resourceSpec)) { return true }
            if (walkOptional(tryExpr.tryBlock)) { return true }
            if (walkList(tryExpr.catchPatterns)) { return true }
            if (walkList(tryExpr.catchBlocks)) { return true }
            if (!hasWalkedDesugar || !walkExprDesugar || tryExpr.desugarExpr.isNone()) {
                let handlers = tryExpr.handlers
                let size = handlers.size
                var index = 0
                while (wkHasNext(handlers, size, index)) {
                    let handler = handlers[index]
                    if (walkOptional(handler.commandPattern)) { return true }
                    if (walkOptional(handler.block)) { return true }
                    if (walkOptional(handler.desugaredLambda)) { return true }
                    index += 1
                }
            }
            if (walkOptional(tryExpr.finallyBlock)) { return true }
            if (walkOptional(tryExpr.tryLambda)) { return true }
            if (walkOptional(tryExpr.finallyLambda)) { return true }
        }
        return false
    }

    private func walkExclaveExprChildren(curNode: Node): Bool {
        if ((let Some(ex) <- (curNode as ExclaveExpr)) && (let Some(block) <- ex.body)) {
            if (walkChild(block)) { return true }
        }
        return false
    }

    private func walkInlineAsmExprChildren(curNode: Node): Bool {
        if (let Some(asmExpr) <- (curNode as InlineAsmExpr)) {
            for (op in asmExpr.operands) {
                if (walkOptional(op.inExpr)) { return true }
                if (op.isSplitInOut || op.inExpr.isNone()) {
                    if (walkOptional(op.outExpr)) { return true }
                }
            }
        }
        return false
    }

    private func walkGlobalAsmDeclChildren(curNode: Node): Bool {
        if (let Some(gasm) <- (curNode as GlobalAsmDecl)) {
            for (op in gasm.operands) {
                if (walkOptional(op.inExpr)) { return true }
            }
        }
        return false
    }

    private func walkThrowExprChildren(curNode: Node): Bool {
        if (let Some(throwExpr) <- (curNode as ThrowExpr)) {
            if (walkOptional(throwExpr.expr)) { return true }
        }
        return false
    }

    private func walkPerformExprChildren(curNode: Node): Bool {
        if (let Some(performExpr) <- (curNode as PerformExpr)) {
            if (walkOptional(performExpr.expr)) { return true }
        }
        return false
    }

    private func walkResumeExprChildren(curNode: Node): Bool {
        if (let Some(resumeExpr) <- (curNode as ResumeExpr)) {
            if (walkOptional(resumeExpr.withExpr)) { return true }
            if (walkOptional(resumeExpr.throwingExpr)) { return true }
        }
        return false
    }

    private func walkReturnExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(returnExpr) <- (curNode as ReturnExpr)) {
            if (!hasWalkedDesugar || !walkExprDesugar || returnExpr.desugarExpr.isNone()) {
                if (walkOptional(returnExpr.expr)) { return true }
            }
        }
        return false
    }

    private func walkForInExprChildren(curNode: Node): Bool {
        if (let Some(forIn) <- (curNode as ForInExpr)) {
            if (walkOptional(forIn.pattern)) { return true }
            if (walkOptional(forIn.inExpression)) { return true }
            if (walkOptional(forIn.patternGuard)) { return true }
            if (walkOptional(forIn.body)) { return true }
        }
        return false
    }

    private func walkWhileExprChildren(curNode: Node): Bool {
        if (let Some(whileExpr) <- (curNode as WhileExpr)) {
            if (walkOptional(whileExpr.condExpr)) { return true }
            if (walkOptional(whileExpr.body)) { return true }
        }
        return false
    }

    private func walkDoWhileExprChildren(curNode: Node): Bool {
        if (let Some(doWhile) <- (curNode as DoWhileExpr)) {
            if (walkOptional(doWhile.body)) { return true }
            if (walkOptional(doWhile.condExpr)) { return true }
        }
        return false
    }

    private func walkAssignExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(assign) <- (curNode as AssignExpr)) {
            // Tuple assignment is lowered before Sema and type-checks the source
            // operands separately from the copies in its generated block.
            if (hasWalkedDesugar && walkExprDesugar && (let Some(desugar) <- assign.desugarExpr) && !(desugar is Block)) {
                return false
            }
            if (walkOptional(assign.leftValue)) { return true }
            if (walkOptional(assign.rightExpr)) { return true }
        }
        return false
    }

    private func walkIncOrDecExprChildren(curNode: Node): Bool {
        if (let Some(incOrDec) <- (curNode as IncOrDecExpr)) {
            if (walkOptional(incOrDec.expr)) { return true }
        }
        return false
    }

    private func walkUnaryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(unary) <- (curNode as UnaryExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && unary.desugarExpr.isSome()) { return false }
            if (walkOptional(unary.expr)) { return true }
        }
        return false
    }

    private func walkBinaryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(binary) <- (curNode as BinaryExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && binary.desugarExpr.isSome()) { return false }
            if (walkOptional(binary.leftExpr)) { return true }
            if (walkOptional(binary.rightExpr)) { return true }
        }
        return false
    }

    private func walkIsExprChildren(curNode: Node): Bool {
        if (let Some(isExpr) <- (curNode as IsExpr)) {
            if (walkOptional(isExpr.leftExpr)) { return true }
            if (walkOptional(isExpr.isType)) { return true }
        }
        return false
    }

    private func walkAsExprChildren(curNode: Node): Bool {
        if (let Some(asExpr) <- (curNode as AsExpr)) {
            if (walkOptional(asExpr.leftExpr)) { return true }
            if (walkOptional(asExpr.asType)) { return true }
        }
        return false
    }

    private func walkBuiltinDeclChildren(curNode: Node): Bool {
        if (let Some(builtinDecl) <- (curNode as BuiltInDecl)) {
            if (walkOptional(builtinDecl.generic)) { return true }
        }
        return false
    }

    private func walkRangeExprChildren(curNode: Node): Bool {
        if (let Some(range) <- (curNode as RangeExpr)) {
            if (walkOptional(range.startExpr)) { return true }
            if (walkOptional(range.stopExpr)) { return true }
            if (walkOptional(range.stepExpr)) { return true }
        }
        return false
    }

    private func walkSubscriptExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(subscript) <- (curNode as SubscriptExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && subscript.desugarExpr.isSome()) { return false }
            if (walkOptional(subscript.baseExpr)) { return true }
            if (walkList(subscript.indexExprs)) { return true }
        }
        return false
    }

    private func walkInterpolationExprChildren(curNode: Node): Bool {
        if (let Some(interpolation) <- (curNode as InterpolationExpr)) {
            if (walkOptional(interpolation.block)) { return true }
        }
        return false
    }

    private func walkStrInterpolationExprChildren(curNode: Node): Bool {
        if (let Some(strInterpolation) <- (curNode as StrInterpolationExpr)) {
            if (walkList(strInterpolation.strPartExprs)) { return true }
        }
        return false
    }

    private func walkLitConstExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(lit) <- (curNode as LitConstExpr)) {
            if (walkOptional(lit.ref)) { return true }
            if (!hasWalkedDesugar || !walkExprDesugar || lit.desugarExpr.isNone()) {
                if (walkOptional(lit.siExpr)) { return true }
            }
        }
        return false
    }

    private func walkFuncArgChildren(curNode: Node): Bool {
        if (let Some(arg) <- (curNode as FuncArg)) {
            if (walkOptional(arg.expr)) { return true }
        }
        return false
    }

    private func walkCallExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(call) <- (curNode as CallExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && (let Some(desugar) <- call.desugarExpr)) {
                // Builtin rewrites carry the argument values. The callee still carries the
                // spelled type or alias, which is also used for unused-import diagnostics.
                if (desugar is ArrayExpr || desugar is PointerExpr || desugar is TypeConvExpr) {
                    return walkOptional(call.baseFunc)
                }
                return false
            }
            if (walkOptional(call.baseFunc)) { return true }
            if (walkExprDesugar && (let Some(desugarArgs) <- call.desugarArgs)) {
                let size = desugarArgs.size
                var index = 0
                while (wkHasNext(desugarArgs, size, index)) {
                    let arg = desugarArgs[index]
                    if (walkOptional(arg)) { return true }
                    index += 1
                }
            } else {
                if (walkList(call.args)) { return true }
            }
        }
        return false
    }

    private func walkMemberAccessChildren(curNode: Node): Bool {
        if (let Some(member) <- (curNode as MemberAccess)) {
            if (walkOptional(member.baseExpr)) { return true }
            if (walkOptionalList(member.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkRefExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(refExpr) <- (curNode as RefExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && refExpr.desugarExpr.isSome()) { return false }
            if (walkOptionalList(refExpr.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkParenExprChildren(curNode: Node): Bool {
        if (let Some(parenExpr) <- (curNode as ParenExpr)) {
            if (walkOptional(parenExpr.expr)) { return true }
        }
        return false
    }

    private func walkLambdaExprChildren(curNode: Node): Bool {
        if (let Some(lambda) <- (curNode as LambdaExpr)) {
            if (walkOptional(lambda.funcBody)) { return true }
        }
        return false
    }

    private func walkIfAvailableExprChildren(curNode: Node): Bool {
        if (let Some(ifAvailable) <- (curNode as IfAvailableExpr)) {
            if (let Some(arg) <- ifAvailable.GetArg()) {
                if (walkChild(arg)) { return true }
            }
            if (let Some(lambda) <- ifAvailable.GetLambda1()) {
                if (walkChild(lambda)) { return true }
            }
            if (let Some(lambda) <- ifAvailable.GetLambda2()) {
                if (walkChild(lambda)) { return true }
            }
        }
        return false
    }

    private func walkTrailClosureExprChildren(curNode: Node): Bool {
        if (let Some(trailing) <- (curNode as TrailingClosureExpr)) {
            if (walkOptional(trailing.expr)) { return true }
            if (walkOptional(trailing.lambda)) { return true }
        }
        return false
    }

    private func walkOptionalExprChildren(curNode: Node): Bool {
        if (let Some(optional) <- (curNode as OptionalExpr)) {
            if (walkOptional(optional.baseExpr)) { return true }
        }
        return false
    }

    private func walkOptionalChainExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(chain) <- (curNode as OptionalChainExpr)) {
            if (!hasWalkedDesugar || !walkExprDesugar || chain.desugarExpr.isNone()) {
                if (walkOptional(chain.expr)) { return true }
            }
        }
        return false
    }

    private func walkArrayLitChildren(curNode: Node): Bool {
        if (let Some(arrayLit) <- (curNode as ArrayLit)) {
            if (walkList(arrayLit.children)) { return true }
        }
        return false
    }

    private func walkArrayExprChildren(curNode: Node): Bool {
        if (let Some(arrayExpr) <- (curNode as ArrayExpr)) {
            if (walkOptional(arrayExpr.typeNode)) { return true }
            if (walkList(arrayExpr.args)) { return true }
        }
        return false
    }

    private func walkPointerExprChildren(curNode: Node): Bool {
        if (let Some(pointer) <- (curNode as PointerExpr)) {
            if (walkOptional(pointer.typeNode)) { return true }
            if (walkOptional(pointer.arg)) { return true }
        }
        return false
    }

    private func walkTupleLitChildren(curNode: Node): Bool {
        if (let Some(tupleLit) <- (curNode as TupleLit)) {
            if (walkList(tupleLit.children)) { return true }
        }
        return false
    }

    private func walkTypeConvExprChildren(curNode: Node): Bool {
        if (let Some(typeConv) <- (curNode as TypeConvExpr)) {
            if (walkOptional(typeConv.typeNode)) { return true }
            if (walkOptional(typeConv.expr)) { return true }
        }
        return false
    }

    private func walkSpawnExprChildren(curNode: Node): Bool {
        if (let Some(spawnExpr) <- (curNode as SpawnExpr)) {
            if (walkOptional(spawnExpr.arg)) { return true }
            if (walkOptional(spawnExpr.task)) { return true }
            if (walkOptional(spawnExpr.futureObj)) { return true }
        }
        return false
    }

    private func walkSynchronizedExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(sync) <- (curNode as SynchronizedExpr)) {
            if (walkOptional(sync.mutex)) { return true }
            if (!hasWalkedDesugar || !walkExprDesugar || sync.desugarExpr.isNone()) {
                if (walkOptional(sync.body)) { return true }
            }
        }
        return false
    }

    private func walkRefTypeChildren(curNode: Node): Bool {
        if (let Some(refType) <- (curNode as RefType)) {
            if (walkOptionalList(refType.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkParenTypeChildren(curNode: Node): Bool {
        if (let Some(parenType) <- (curNode as ParenType)) {
            if (walkOptional(parenType.innerType)) { return true }
        }
        return false
    }

    private func walkQualifiedTypeChildren(curNode: Node): Bool {
        if (let Some(qualified) <- (curNode as QualifiedType)) {
            if (walkOptional(qualified.baseType)) { return true }
            if (walkOptionalList(qualified.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkOptionTypeChildren(curNode: Node): Bool {
        if (let Some(optionType) <- (curNode as OptionType)) {
            if (walkOptional(optionType.desugarType)) { return true }
            if (walkOptional(optionType.componentType)) { return true }
        }
        return false
    }

    private func walkConstantTypeChildren(curNode: Node): Bool {
        if (let Some(constantType) <- (curNode as ConstantType)) {
            if (walkOptional(constantType.constantExpr)) { return true }
        }
        return false
    }

    private func walkVarrayTypeChildren(curNode: Node): Bool {
        if (let Some(varrayType) <- (curNode as VArrayType)) {
            if (walkOptional(varrayType.typeArgument)) { return true }
            if (walkOptional(varrayType.constantType)) { return true }
        }
        return false
    }

    private func walkFuncTypeChildren(curNode: Node): Bool {
        if (let Some(funcType) <- (curNode as FuncType)) {
            if (walkList(funcType.paramTypes)) { return true }
            if (walkOptional(funcType.retType)) { return true }
        }
        return false
    }

    private func walkTupleTypeChildren(curNode: Node): Bool {
        if (let Some(tupleType) <- (curNode as TupleType)) {
            if (walkList(tupleType.fieldTypes)) { return true }
        }
        return false
    }

    private func walkGenericChildren(curNode: Node): Bool {
        if (let Some(generic) <- (curNode as Generic)) {
            if (walkList(generic.typeParameters)) { return true }
            if (walkList(generic.genericConstraints)) { return true }
        }
        return false
    }

    private func walkGenericConstraintChildren(curNode: Node): Bool {
        if (let Some(constraint) <- (curNode as GenericConstraint)) {
            if (walkOptional(constraint.refType)) { return true }
            if (walkList(constraint.upperBounds)) { return true }
        }
        return false
    }

    private func walkConstPatternChildren(curNode: Node): Bool {
        if (let Some(constPattern) <- (curNode as ConstPattern)) {
            if (walkOptional(constPattern.literal)) { return true }
            if (walkOptional(constPattern.operatorCallExpr)) { return true }
        }
        return false
    }

    private func walkVarPatternChildren(curNode: Node): Bool {
        if (let Some(varPattern) <- (curNode as VarPattern)) {
            if (walkOptional(varPattern.varDecl)) { return true }
        }
        return false
    }

    private func walkTuplePatternChildren(curNode: Node): Bool {
        if (let Some(tuplePattern) <- (curNode as TuplePattern)) {
            if (walkList(tuplePattern.patterns)) { return true }
        }
        return false
    }

    private func walkTypePatternChildren(curNode: Node): Bool {
        if (let Some(typePattern) <- (curNode as TypePattern)) {
            if (walkOptional(typePattern.pattern)) { return true }
            if (walkOptional(typePattern.typeNode)) { return true }
        }
        return false
    }

    private func walkEnumPatternChildren(curNode: Node): Bool {
        if (let Some(enumPattern) <- (curNode as EnumPattern)) {
            if (walkOptional(enumPattern.constructor)) { return true }
            if (walkList(enumPattern.patterns)) { return true }
        }
        return false
    }

    private func walkVarOrEnumPatternChildren(curNode: Node): Bool {
        if (let Some(varOrEnum) <- (curNode as VarOrEnumPattern)) {
            if (walkOptional(varOrEnum.pattern)) { return true }
        }
        return false
    }

    private func walkExceptTypePatternChildren(curNode: Node): Bool {
        if (let Some(exceptPattern) <- (curNode as ExceptTypePattern)) {
            if (walkOptional(exceptPattern.pattern)) { return true }
            if (walkList(exceptPattern.types)) { return true }
        }
        return false
    }

    private func walkCommandTypePatternChildren(curNode: Node): Bool {
        if (let Some(commandPattern) <- (curNode as CommandTypePattern)) {
            if (walkOptional(commandPattern.pattern)) { return true }
            if (walkList(commandPattern.types)) { return true }
        }
        return false
    }

    private func walkAnnotationChildren(curNode: Node): Bool {
        if (let Some(annotation) <- (curNode as Annotation)) {
            if (walkOptional(annotation.baseExpr)) { return true }
            if (walkList(annotation.args)) { return true }
        }
        return false
    }

    private func walkMacroExpandExprChildren(curNode: Node): Bool {
        if (let Some(macroExpr) <- (curNode as MacroExpandExpr)) {
            if (walkMacroInvocation(macroExpr.invocation)) { return true }
        }
        return false
    }

    private func walkMacroExpandDeclChildren(curNode: Node): Bool {
        if (let Some(macroDecl) <- (curNode as MacroExpandDecl)) {
            if (walkMacroInvocation(macroDecl.invocation)) { return true }
        }
        return false
    }

    private func walkMacroExpandParamChildren(curNode: Node): Bool {
        if (let Some(macroParam) <- (curNode as MacroExpandParam)) {
            if (walkMacroInvocation(macroParam.invocation)) { return true }
        }
        return false
    }
}

public type ConstWalker = Walker
