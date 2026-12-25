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
        if (!useLocalVisited) {
            let cur = CurrentBodyResults()
            if (cur.isSome()) {
                hasActiveBodyResults = true
                activeBodyResultsSnapshot = cur
            } else {
                hasActiveBodyResults = false
                activeBodyResultsSnapshot = None
            }
        } else {
            hasActiveBodyResults = false
            activeBodyResultsSnapshot = None
        }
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
                if (parallelForeignVisits.isNone()) { parallelForeignVisits = Some(HashSet<Int64>()) }
                return parallelForeignVisits.getOrThrow().add(curNode.objectId)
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

    private func walkExprOption(node: Option<Expr>): Bool {
        if (let Some(value) <- node) {
            return walkChild(value)
        }
        return false
    }

    private func walkTypeOption(node: Option<Type>): Bool {
        if (let Some(value) <- node) {
            return walkChild(value)
        }
        return false
    }

    private func walkPatternOption(node: Option<Pattern>): Bool {
        if (let Some(value) <- node) {
            return walkChild(value)
        }
        return false
    }

    private func walkAnnotationList(list: Option<ArrayList<Annotation>>): Bool {
        if (let Some(nodes) <- list) {
            let size = nodes.size
            var index = 0
            while (wkHasNext(nodes, size, index)) {
                if (walkChild(nodes[index])) { return true }
                index++
            }
        }
        return false
    }

    private func walkModifierList(list: Option<ArrayList<Modifier>>): Bool {
        if (let Some(nodes) <- list) {
            let size = nodes.size
            var index = 0
            while (wkHasNext(nodes, size, index)) {
                if (walkChild(nodes[index])) { return true }
                index++
            }
        }
        return false
    }

    private func walkTypeList(list: Option<ArrayList<Type>>): Bool {
        if (let Some(nodes) <- list) {
            let size = nodes.size
            var index = 0
            while (wkHasNext(nodes, size, index)) {
                if (walkChild(nodes[index])) { return true }
                index++
            }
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
                if (walkAnnotationList(decl.GetAnnotationsOrNone())) { return true }
                if (let Some(array) <- decl.annotationsArray) {
                    if (walkChild(array)) { return true }
                }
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
            let wkXs2 = featureSet.content
            let wkN2 = wkXs2.size
            var wkI2 = 0
            while (wkHasNext(wkXs2, wkN2, wkI2)) {
                let feature = wkXs2[wkI2]
                if (walkChild(feature)) { return true }
                wkI2 += 1
            }
        }
        return false
    }

    private func walkFeaturesDirectiveChildren(curNode: Node): Bool {
        if (let Some(features) <- (curNode as FeaturesDirective)) {
            let wkXs3 = features.annotations
            let wkN3 = wkXs3.size
            var wkI3 = 0
            while (wkHasNext(wkXs3, wkN3, wkI3)) {
                let annotation = wkXs3[wkI3]
                if (walkChild(annotation)) { return true }
                wkI3 += 1
            }
            if (let Some(set) <- features.featuresSet) {
                if (walkChild(set)) { return true }
            }
        }
        return false
    }

    private func walkImportContentChildren(curNode: Node): Bool {
        if (let Some(content) <- (curNode as ImportContent)) {
            let wkXs4 = content.items
            let wkN4 = wkXs4.size
            var wkI4 = 0
            while (wkHasNext(wkXs4, wkN4, wkI4)) {
                let item = wkXs4[wkI4]
                if (walkChild(item)) { return true }
                wkI4 += 1
            }
        }
        return false
    }

    private func walkImportSpecChildren(curNode: Node): Bool {
        if (let Some(importSpec) <- (curNode as ImportSpec)) {
            if (let Some(modifier) <- importSpec.modifier) {
                if (walkChild(modifier)) { return true }
            }
            if (walkChild(importSpec.content)) { return true }
            let wkXs5 = importSpec.annotations
            let wkN5 = wkXs5.size
            var wkI5 = 0
            while (wkHasNext(wkXs5, wkN5, wkI5)) {
                let annotation = wkXs5[wkI5]
                if (walkChild(annotation)) { return true }
                wkI5 += 1
            }
        }
        return false
    }

    private func walkPackageSpecChildren(curNode: Node): Bool {
        if (let Some(packageSpec) <- (curNode as PackageSpec)) {
            if (let Some(modifier) <- packageSpec.modifier) {
                if (walkChild(modifier)) { return true }
            }
        }
        return false
    }

    private func walkPackageChildren(curNode: Node): Bool {
        if (let Some(pkg) <- (curNode as Package)) {
            let wkXs6 = pkg.genericInstantiatedDecls
            let wkN6 = wkXs6.size
            var wkI6 = 0
            while (wkHasNext(wkXs6, wkN6, wkI6)) {
                let decl = wkXs6[wkI6]
                if (walkChild(decl)) { return true }
                wkI6 += 1
            }
            let wkXs7 = pkg.files
            let wkN7 = wkXs7.size
            var wkI7 = 0
            while (wkHasNext(wkXs7, wkN7, wkI7)) {
                let file = wkXs7[wkI7]
                if (walkChild(file)) { return true }
                wkI7 += 1
            }
            let wkXs8 = pkg.srcImportedNonGenericDecls
            let wkN8 = wkXs8.size
            var wkI8 = 0
            while (wkHasNext(wkXs8, wkN8, wkI8)) {
                let decl = wkXs8[wkI8]
                if (walkChild(decl)) { return true }
                wkI8 += 1
            }
        }
        return false
    }

    private func walkFileChildren(curNode: Node): Bool {
        if (let Some(file) <- (curNode as File)) {
            if (let Some(feature) <- file.feature) {
                if (walkChild(feature)) { return true }
            }
            if (let Some(pkgSpec) <- file.packageSpec) {
                if (walkChild(pkgSpec)) { return true }
            }
            let wkXs9 = file.imports
            let wkN9 = wkXs9.size
            var wkI9 = 0
            while (wkHasNext(wkXs9, wkN9, wkI9)) {
                let importSpec = wkXs9[wkI9]
                if (walkChild(importSpec)) { return true }
                wkI9 += 1
            }
            let wkXs10 = file.exportedInternalDecls
            let wkN10 = wkXs10.size
            var wkI10 = 0
            while (wkHasNext(wkXs10, wkN10, wkI10)) {
                let decl = wkXs10[wkI10]
                if (walkChild(decl)) { return true }
                wkI10 += 1
            }
            let wkXs11 = file.decls
            let wkN11 = wkXs11.size
            var wkI11 = 0
            while (wkHasNext(wkXs11, wkN11, wkI11)) {
                let decl = wkXs11[wkI11]
                if (walkChild(decl)) { return true }
                wkI11 += 1
            }
        }
        return false
    }

    private func walkEnumDeclChildren(curNode: Node): Bool {
        if (let Some(enumDecl) <- (curNode as EnumDecl)) {
            if (let Some(generic) <- enumDecl.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs12 = enumDecl.inheritedTypes
            let wkN12 = wkXs12.size
            var wkI12 = 0
            while (wkHasNext(wkXs12, wkN12, wkI12)) {
                let ty = wkXs12[wkI12]
                if (walkChild(ty)) { return true }
                wkI12 += 1
            }
            let wkXs13 = enumDecl.constructors
            let wkN13 = wkXs13.size
            var wkI13 = 0
            while (wkHasNext(wkXs13, wkN13, wkI13)) {
                let constructor = wkXs13[wkI13]
                if (walkChild(constructor)) { return true }
                wkI13 += 1
            }
            let wkXs14 = enumDecl.members
            let wkN14 = wkXs14.size
            var wkI14 = 0
            while (wkHasNext(wkXs14, wkN14, wkI14)) {
                let member = wkXs14[wkI14]
                if (walkChild(member)) { return true }
                wkI14 += 1
            }
        }
        return false
    }

    private func walkTypeAliasDeclChildren(curNode: Node): Bool {
        if (let Some(typeAlias) <- (curNode as TypeAliasDecl)) {
            if (let Some(generic) <- typeAlias.generic) {
                if (walkChild(generic)) { return true }
            }
            if (walkTypeOption(typeAlias.typeNode)) { return true }
        }
        return false
    }

    private func walkFuncParamListChildren(curNode: Node): Bool {
        if (let Some(paramList) <- (curNode as FuncParamList)) {
            let wkXs15 = paramList.params
            let wkN15 = wkXs15.size
            var wkI15 = 0
            while (wkHasNext(wkXs15, wkN15, wkI15)) {
                let param = wkXs15[wkI15]
                if (walkChild(param)) { return true }
                wkI15 += 1
            }
        }
        return false
    }

    private func walkFuncBodyChildren(curNode: Node): Bool {
        if (let Some(funcBody) <- (curNode as FuncBody)) {
            if (let Some(generic) <- funcBody.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs16 = funcBody.paramLists
            let wkN16 = wkXs16.size
            var wkI16 = 0
            while (wkHasNext(wkXs16, wkN16, wkI16)) {
                let params = wkXs16[wkI16]
                if (walkChild(params)) { return true }
                wkI16 += 1
            }
            if (walkTypeOption(funcBody.retType)) { return true }
            if (let Some(body) <- funcBody.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkFuncParamChildren(curNode: Node): Bool {
        if (let Some(funcParam) <- (curNode as FuncParam)) {
            if (walkTypeOption(funcParam.typeNode)) { return true }
            if (walkExprOption(funcParam.assignment)) { return true }
            if (let Some(desugarDecl) <- funcParam.desugarDecl) {
                if (walkChild(desugarDecl)) { return true }
            }
        }
        return false
    }

    private func walkFuncDeclChildren(curNode: Node): Bool {
        if (let Some(funcDecl) <- (curNode as FuncDecl)) {
            if (walkModifierList(funcDecl.GetModifiersOrNone())) { return true }
            if (let Some(body) <- funcDecl.funcBody) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkMacroDeclChildren(curNode: Node): Bool {
        if (let Some(macroDecl) <- (curNode as MacroDecl)) {
            if (walkModifierList(macroDecl.GetModifiersOrNone())) { return true }
            if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                if (walkChild(desugarDecl)) { return true }
            } else if (let Some(body) <- macroDecl.funcBody) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkMainDeclChildren(curNode: Node): Bool {
        if (let Some(mainDecl) <- (curNode as MainDecl)) {
            if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                if (walkChild(desugarDecl)) { return true }
            } else if (let Some(body) <- mainDecl.funcBody) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkPrimaryCtorDeclChildren(curNode: Node): Bool {
        if (let Some(primaryCtor) <- (curNode as PrimaryCtorDecl)) {
            if (walkModifierList(primaryCtor.GetModifiersOrNone())) { return true }
            if (let Some(body) <- primaryCtor.funcBody) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkPropDeclChildren(curNode: Node): Bool {
        if (let Some(propDecl) <- (curNode as PropDecl)) {
            if (walkModifierList(propDecl.GetModifiersOrNone())) { return true }
            if (walkTypeOption(propDecl.typeNode)) { return true }
            let wkXs21 = propDecl.getters
            let wkN21 = wkXs21.size
            var wkI21 = 0
            while (wkHasNext(wkXs21, wkN21, wkI21)) {
                let getter = wkXs21[wkI21]
                if (walkChild(getter)) { return true }
                wkI21 += 1
            }
            let wkXs22 = propDecl.setters
            let wkN22 = wkXs22.size
            var wkI22 = 0
            while (wkHasNext(wkXs22, wkN22, wkI22)) {
                let setter = wkXs22[wkI22]
                if (walkChild(setter)) { return true }
                wkI22 += 1
            }
        }
        return false
    }

    private func walkVarWithPatternDeclChildren(curNode: Node): Bool {
        if (let Some(varWithPattern) <- (curNode as VarWithPatternDecl)) {
            if (walkPatternOption(varWithPattern.irrefutablePattern)) { return true }
            if (walkTypeOption(varWithPattern.typeNode)) { return true }
            if (walkExprOption(varWithPattern.initializer)) { return true }
        }
        return false
    }

    private func walkVarDeclChildren(curNode: Node): Bool {
        if (let Some(varDecl) <- (curNode as VarDecl)) {
            if (walkModifierList(varDecl.GetModifiersOrNone())) { return true }
            if (walkTypeOption(varDecl.typeNode)) { return true }
            if (walkExprOption(varDecl.initializer)) { return true }
        }
        return false
    }

    private func walkClassBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as ClassBody)) {
            let wkXs24 = body.decls
            let wkN24 = wkXs24.size
            var wkI24 = 0
            while (wkHasNext(wkXs24, wkN24, wkI24)) { let decl = wkXs24[wkI24]; if (walkChild(decl)) { return true }; wkI24 += 1 }
        }
        return false
    }

    private func walkStructBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as StructBody)) {
            let wkXs25 = body.decls
            let wkN25 = wkXs25.size
            var wkI25 = 0
            while (wkHasNext(wkXs25, wkN25, wkI25)) { let decl = wkXs25[wkI25]; if (walkChild(decl)) { return true }; wkI25 += 1 }
        }
        return false
    }

    private func walkInterfaceBodyChildren(curNode: Node): Bool {
        if (let Some(body) <- (curNode as InterfaceBody)) {
            let wkXs26 = body.decls
            let wkN26 = wkXs26.size
            var wkI26 = 0
            while (wkHasNext(wkXs26, wkN26, wkI26)) { let decl = wkXs26[wkI26]; if (walkChild(decl)) { return true }; wkI26 += 1 }
        }
        return false
    }

    private func walkClassDeclChildren(curNode: Node): Bool {
        if (let Some(classDecl) <- (curNode as ClassDecl)) {
            if (walkModifierList(classDecl.GetModifiersOrNone())) { return true }
            if (let Some(generic) <- classDecl.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs28 = classDecl.inheritedTypes
            let wkN28 = wkXs28.size
            var wkI28 = 0
            while (wkHasNext(wkXs28, wkN28, wkI28)) {
                let ty = wkXs28[wkI28]
                if (walkChild(ty)) { return true }
                wkI28 += 1
            }
            if (let Some(body) <- classDecl.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkStructDeclChildren(curNode: Node): Bool {
        if (let Some(structDecl) <- (curNode as StructDecl)) {
            if (walkModifierList(structDecl.GetModifiersOrNone())) { return true }
            if (let Some(generic) <- structDecl.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs30 = structDecl.inheritedTypes
            let wkN30 = wkXs30.size
            var wkI30 = 0
            while (wkHasNext(wkXs30, wkN30, wkI30)) {
                let ty = wkXs30[wkI30]
                if (walkChild(ty)) { return true }
                wkI30 += 1
            }
            if (let Some(body) <- structDecl.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkInterfaceDeclChildren(curNode: Node): Bool {
        if (let Some(interfaceDecl) <- (curNode as InterfaceDecl)) {
            if (walkModifierList(interfaceDecl.GetModifiersOrNone())) { return true }
            if (let Some(generic) <- interfaceDecl.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs32 = interfaceDecl.inheritedTypes
            let wkN32 = wkXs32.size
            var wkI32 = 0
            while (wkHasNext(wkXs32, wkN32, wkI32)) {
                let ty = wkXs32[wkI32]
                if (walkChild(ty)) { return true }
                wkI32 += 1
            }
            if (let Some(body) <- interfaceDecl.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkExtendDeclChildren(curNode: Node): Bool {
        if (let Some(extendDecl) <- (curNode as ExtendDecl)) {
            if (walkTypeOption(extendDecl.extendedType)) { return true }
            let wkXs33 = extendDecl.inheritedTypes
            let wkN33 = wkXs33.size
            var wkI33 = 0
            while (wkHasNext(wkXs33, wkN33, wkI33)) {
                let ty = wkXs33[wkI33]
                if (walkChild(ty)) { return true }
                wkI33 += 1
            }
            if (let Some(generic) <- extendDecl.generic) {
                if (walkChild(generic)) { return true }
            }
            let wkXs34 = extendDecl.members
            let wkN34 = wkXs34.size
            var wkI34 = 0
            while (wkHasNext(wkXs34, wkN34, wkI34)) {
                let memberDecl = wkXs34[wkI34]
                if (walkChild(memberDecl)) { return true }
                wkI34 += 1
            }
        }
        return false
    }

    private func walkBlockChildren(curNode: Node): Bool {
        if (let Some(block) <- (curNode as Block)) {
            let wkXs35 = block.body
            let wkN35 = wkXs35.size
            var wkI35 = 0
            while (wkHasNext(wkXs35, wkN35, wkI35)) {
                let node = wkXs35[wkI35]
                if (walkChild(node)) { return true }
                wkI35 += 1
            }
        }
        return false
    }

    private func walkIfExprChildren(curNode: Node): Bool {
        if (let Some(ifExpr) <- (curNode as IfExpr)) {
            if (walkExprOption(ifExpr.condExpr)) { return true }
            if (let Some(thenBody) <- ifExpr.thenBody) {
                if (walkChild(thenBody)) { return true }
            }
            if (ifExpr.hasElse) {
                if (walkExprOption(ifExpr.elseBody)) { return true }
            }
        }
        return false
    }

    private func walkLetPatternDestructorChildren(curNode: Node): Bool {
        if (let Some(letPattern) <- (curNode as LetPatternDestructor)) {
            let wkXs36 = letPattern.patterns
            let wkN36 = wkXs36.size
            var wkI36 = 0
            while (wkHasNext(wkXs36, wkN36, wkI36)) {
                let patternValue = wkXs36[wkI36]
                if (walkChild(patternValue)) { return true }
                wkI36 += 1
            }
            if (walkExprOption(letPattern.initializer)) { return true }
        }
        return false
    }

    private func walkQuoteExprChildren(curNode: Node): Bool {
        if (let Some(quoteExpr) <- (curNode as QuoteExpr)) {
            let wkXs37 = quoteExpr.exprs
            let wkN37 = wkXs37.size
            var wkI37 = 0
            while (wkHasNext(wkXs37, wkN37, wkI37)) {
                let exprValue = wkXs37[wkI37]
                if (walkChild(exprValue)) { return true }
                wkI37 += 1
            }
        }
        return false
    }

    private func walkMatchCaseChildren(curNode: Node): Bool {
        if (let Some(matchCase) <- (curNode as MatchCase)) {
            let wkXs38 = matchCase.patterns
            let wkN38 = wkXs38.size
            var wkI38 = 0
            while (wkHasNext(wkXs38, wkN38, wkI38)) {
                let patternValue = wkXs38[wkI38]
                if (walkChild(patternValue)) { return true }
                wkI38 += 1
            }
            if (walkExprOption(matchCase.patternGuard)) { return true }
            if (let Some(body) <- matchCase.exprOrDecls) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkMatchCaseOtherChildren(curNode: Node): Bool {
        if (let Some(other) <- (curNode as MatchCaseOther)) {
            if (walkExprOption(other.matchExpr)) { return true }
            if (let Some(body) <- other.exprOrDecls) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkMatchExprChildren(curNode: Node): Bool {
        if (let Some(matchExpr) <- (curNode as MatchExpr)) {
            if (matchExpr.matchMode) {
                if (walkExprOption(matchExpr.selector)) { return true }
                let wkXs39 = matchExpr.matchCases
                let wkN39 = wkXs39.size
                var wkI39 = 0
                while (wkHasNext(wkXs39, wkN39, wkI39)) {
                    let matchCase = wkXs39[wkI39]
                    if (walkChild(matchCase)) { return true }
                    wkI39 += 1
                }
            } else {
                let wkXs40 = matchExpr.matchCaseOthers
                let wkN40 = wkXs40.size
                var wkI40 = 0
                while (wkHasNext(wkXs40, wkN40, wkI40)) {
                    let other = wkXs40[wkI40]
                    if (walkChild(other)) { return true }
                    wkI40 += 1
                }
            }
        }
        return false
    }

    private func walkTryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(tryExpr) <- (curNode as TryExpr)) {
            let wkXs41 = tryExpr.resourceSpec
            let wkN41 = wkXs41.size
            var wkI41 = 0
            while (wkHasNext(wkXs41, wkN41, wkI41)) {
                let resource = wkXs41[wkI41]
                if (walkChild(resource)) { return true }
                wkI41 += 1
            }
            if (let Some(blockValue) <- tryExpr.tryBlock) {
                if (walkChild(blockValue)) { return true }
            }
            let wkXs42 = tryExpr.catchPatterns
            let wkN42 = wkXs42.size
            var wkI42 = 0
            while (wkHasNext(wkXs42, wkN42, wkI42)) {
                let patternValue = wkXs42[wkI42]
                if (walkChild(patternValue)) { return true }
                wkI42 += 1
            }
            let wkXs43 = tryExpr.catchBlocks
            let wkN43 = wkXs43.size
            var wkI43 = 0
            while (wkHasNext(wkXs43, wkN43, wkI43)) {
                let blockValue = wkXs43[wkI43]
                if (walkChild(blockValue)) { return true }
                wkI43 += 1
            }
            if (!hasWalkedDesugar || !walkExprDesugar || tryExpr.desugarExpr.isNone()) {
                let wkXs44 = tryExpr.handlers
                let wkN44 = wkXs44.size
                var wkI44 = 0
                while (wkHasNext(wkXs44, wkN44, wkI44)) {
                    let handler = wkXs44[wkI44]
                    if (walkPatternOption(handler.commandPattern)) { return true }
                    if (let Some(blockValue) <- handler.block) {
                        if (walkChild(blockValue)) { return true }
                    }
                    if (let Some(lambda) <- handler.desugaredLambda) {
                        if (walkChild(lambda)) { return true }
                    }
                    wkI44 += 1
                }
            }
            if (let Some(blockValue) <- tryExpr.finallyBlock) {
                if (walkChild(blockValue)) { return true }
            }
            if (let Some(lambda) <- tryExpr.tryLambda) {
                if (walkChild(lambda)) { return true }
            }
            if (let Some(lambda) <- tryExpr.finallyLambda) {
                if (walkChild(lambda)) { return true }
            }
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
                if (walkExprOption(op.inExpr)) { return true }
                if (op.isSplitInOut || op.inExpr.isNone()) {
                    if (walkExprOption(op.outExpr)) { return true }
                }
            }
        }
        return false
    }

    private func walkGlobalAsmDeclChildren(curNode: Node): Bool {
        if (let Some(gasm) <- (curNode as GlobalAsmDecl)) {
            for (op in gasm.operands) {
                if (walkExprOption(op.inExpr)) { return true }
            }
        }
        return false
    }

    private func walkThrowExprChildren(curNode: Node): Bool {
        if (let Some(throwExpr) <- (curNode as ThrowExpr)) {
            if (walkExprOption(throwExpr.expr)) { return true }
        }
        return false
    }

    private func walkPerformExprChildren(curNode: Node): Bool {
        if (let Some(performExpr) <- (curNode as PerformExpr)) {
            if (walkExprOption(performExpr.expr)) { return true }
        }
        return false
    }

    private func walkResumeExprChildren(curNode: Node): Bool {
        if (let Some(resumeExpr) <- (curNode as ResumeExpr)) {
            if (walkExprOption(resumeExpr.withExpr)) { return true }
            if (walkExprOption(resumeExpr.throwingExpr)) { return true }
        }
        return false
    }

    private func walkReturnExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(returnExpr) <- (curNode as ReturnExpr)) {
            if (!hasWalkedDesugar || !walkExprDesugar || returnExpr.desugarExpr.isNone()) {
                if (walkExprOption(returnExpr.expr)) { return true }
            }
        }
        return false
    }

    private func walkForInExprChildren(curNode: Node): Bool {
        if (let Some(forIn) <- (curNode as ForInExpr)) {
            if (walkPatternOption(forIn.pattern)) { return true }
            if (walkExprOption(forIn.inExpression)) { return true }
            if (walkExprOption(forIn.patternGuard)) { return true }
            if (let Some(body) <- forIn.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkWhileExprChildren(curNode: Node): Bool {
        if (let Some(whileExpr) <- (curNode as WhileExpr)) {
            if (walkExprOption(whileExpr.condExpr)) { return true }
            if (let Some(body) <- whileExpr.body) {
                if (walkChild(body)) { return true }
            }
        }
        return false
    }

    private func walkDoWhileExprChildren(curNode: Node): Bool {
        if (let Some(doWhile) <- (curNode as DoWhileExpr)) {
            if (let Some(body) <- doWhile.body) {
                if (walkChild(body)) { return true }
            }
            if (walkExprOption(doWhile.condExpr)) { return true }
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
            if (walkExprOption(assign.leftValue)) { return true }
            if (walkExprOption(assign.rightExpr)) { return true }
        }
        return false
    }

    private func walkIncOrDecExprChildren(curNode: Node): Bool {
        if (let Some(incOrDec) <- (curNode as IncOrDecExpr)) {
            if (walkExprOption(incOrDec.expr)) { return true }
        }
        return false
    }

    private func walkUnaryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(unary) <- (curNode as UnaryExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && unary.desugarExpr.isSome()) { return false }
            if (walkExprOption(unary.expr)) { return true }
        }
        return false
    }

    private func walkBinaryExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(binary) <- (curNode as BinaryExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && binary.desugarExpr.isSome()) { return false }
            if (walkExprOption(binary.leftExpr)) { return true }
            if (walkExprOption(binary.rightExpr)) { return true }
        }
        return false
    }

    private func walkIsExprChildren(curNode: Node): Bool {
        if (let Some(isExpr) <- (curNode as IsExpr)) {
            if (walkExprOption(isExpr.leftExpr)) { return true }
            if (walkTypeOption(isExpr.isType)) { return true }
        }
        return false
    }

    private func walkAsExprChildren(curNode: Node): Bool {
        if (let Some(asExpr) <- (curNode as AsExpr)) {
            if (walkExprOption(asExpr.leftExpr)) { return true }
            if (walkTypeOption(asExpr.asType)) { return true }
        }
        return false
    }

    private func walkBuiltinDeclChildren(curNode: Node): Bool {
        if (let Some(builtinDecl) <- (curNode as BuiltInDecl)) {
            if (let Some(generic) <- builtinDecl.generic) {
                if (walkChild(generic)) { return true }
            }
        }
        return false
    }

    private func walkRangeExprChildren(curNode: Node): Bool {
        if (let Some(range) <- (curNode as RangeExpr)) {
            if (walkExprOption(range.startExpr)) { return true }
            if (walkExprOption(range.stopExpr)) { return true }
            if (walkExprOption(range.stepExpr)) { return true }
        }
        return false
    }

    private func walkSubscriptExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(subscript) <- (curNode as SubscriptExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && subscript.desugarExpr.isSome()) { return false }
            if (walkExprOption(subscript.baseExpr)) { return true }
            let wkXs45 = subscript.indexExprs
            let wkN45 = wkXs45.size
            var wkI45 = 0
            while (wkHasNext(wkXs45, wkN45, wkI45)) {
                let exprValue = wkXs45[wkI45]
                if (walkChild(exprValue)) { return true }
                wkI45 += 1
            }
        }
        return false
    }

    private func walkInterpolationExprChildren(curNode: Node): Bool {
        if (let Some(interpolation) <- (curNode as InterpolationExpr)) {
            if (let Some(blockValue) <- interpolation.block) {
                if (walkChild(blockValue)) { return true }
            }
        }
        return false
    }

    private func walkStrInterpolationExprChildren(curNode: Node): Bool {
        if (let Some(strInterpolation) <- (curNode as StrInterpolationExpr)) {
            let wkXs46 = strInterpolation.strPartExprs
            let wkN46 = wkXs46.size
            var wkI46 = 0
            while (wkHasNext(wkXs46, wkN46, wkI46)) {
                let exprValue = wkXs46[wkI46]
                if (walkChild(exprValue)) { return true }
                wkI46 += 1
            }
        }
        return false
    }

    private func walkLitConstExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(lit) <- (curNode as LitConstExpr)) {
            if (let Some(refType) <- lit.ref) {
                if (walkChild(refType)) { return true }
            }
            if (!hasWalkedDesugar || !walkExprDesugar || lit.desugarExpr.isNone()) {
                if (let Some(siExpr) <- lit.siExpr) {
                    if (walkChild(siExpr)) { return true }
                }
            }
        }
        return false
    }

    private func walkFuncArgChildren(curNode: Node): Bool {
        if (let Some(arg) <- (curNode as FuncArg)) {
            if (walkExprOption(arg.expr)) { return true }
        }
        return false
    }

    private func walkCallExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(call) <- (curNode as CallExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && (let Some(desugar) <- call.desugarExpr)) {
                // Builtin rewrites carry the argument values. The callee still carries the
                // spelled type or alias, which is also used for unused-import diagnostics.
                if (desugar is ArrayExpr || desugar is PointerExpr || desugar is TypeConvExpr) {
                    return walkExprOption(call.baseFunc)
                }
                return false
            }
            if (walkExprOption(call.baseFunc)) { return true }
            if (walkExprDesugar && (let Some(desugarArgs) <- call.desugarArgs)) {
                let wkXs47 = desugarArgs
                let wkN47 = wkXs47.size
                var wkI47 = 0
                while (wkHasNext(wkXs47, wkN47, wkI47)) {
                    let arg = wkXs47[wkI47]
                    if (let Some(value) <- arg) {
                        if (walkChild(value)) { return true }
                    }
                    wkI47 += 1
                }
            } else {
                let wkXs48 = call.args
                let wkN48 = wkXs48.size
                var wkI48 = 0
                while (wkHasNext(wkXs48, wkN48, wkI48)) {
                    let arg = wkXs48[wkI48]
                    if (walkChild(arg)) { return true }
                    wkI48 += 1
                }
            }
        }
        return false
    }

    private func walkMemberAccessChildren(curNode: Node): Bool {
        if (let Some(member) <- (curNode as MemberAccess)) {
            if (walkExprOption(member.baseExpr)) { return true }
            if (walkTypeList(member.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkRefExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(refExpr) <- (curNode as RefExpr)) {
            if (hasWalkedDesugar && walkExprDesugar && refExpr.desugarExpr.isSome()) { return false }
            if (walkTypeList(refExpr.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkParenExprChildren(curNode: Node): Bool {
        if (let Some(parenExpr) <- (curNode as ParenExpr)) {
            if (walkExprOption(parenExpr.expr)) { return true }
        }
        return false
    }

    private func walkLambdaExprChildren(curNode: Node): Bool {
        if (let Some(lambda) <- (curNode as LambdaExpr)) {
            if (let Some(body) <- lambda.funcBody) {
                if (walkChild(body)) { return true }
            }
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
            if (walkExprOption(trailing.expr)) { return true }
            if (let Some(lambda) <- trailing.lambda) {
                if (walkChild(lambda)) { return true }
            }
        }
        return false
    }

    private func walkOptionalExprChildren(curNode: Node): Bool {
        if (let Some(optional) <- (curNode as OptionalExpr)) {
            if (walkExprOption(optional.baseExpr)) { return true }
        }
        return false
    }

    private func walkOptionalChainExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(chain) <- (curNode as OptionalChainExpr)) {
            if (!hasWalkedDesugar || !walkExprDesugar || chain.desugarExpr.isNone()) {
                if (walkExprOption(chain.expr)) { return true }
            }
        }
        return false
    }

    private func walkArrayLitChildren(curNode: Node): Bool {
        if (let Some(arrayLit) <- (curNode as ArrayLit)) {
            let wkXs51 = arrayLit.children
            let wkN51 = wkXs51.size
            var wkI51 = 0
            while (wkHasNext(wkXs51, wkN51, wkI51)) {
                let exprValue = wkXs51[wkI51]
                if (walkChild(exprValue)) { return true }
                wkI51 += 1
            }
        }
        return false
    }

    private func walkArrayExprChildren(curNode: Node): Bool {
        if (let Some(arrayExpr) <- (curNode as ArrayExpr)) {
            if (walkTypeOption(arrayExpr.typeNode)) { return true }
            let wkXs52 = arrayExpr.args
            let wkN52 = wkXs52.size
            var wkI52 = 0
            while (wkHasNext(wkXs52, wkN52, wkI52)) {
                let arg = wkXs52[wkI52]
                if (walkChild(arg)) { return true }
                wkI52 += 1
            }
        }
        return false
    }

    private func walkPointerExprChildren(curNode: Node): Bool {
        if (let Some(pointer) <- (curNode as PointerExpr)) {
            if (walkTypeOption(pointer.typeNode)) { return true }
            if (let Some(argValue) <- pointer.arg) {
                if (walkChild(argValue)) { return true }
            }
        }
        return false
    }

    private func walkTupleLitChildren(curNode: Node): Bool {
        if (let Some(tupleLit) <- (curNode as TupleLit)) {
            let wkXs53 = tupleLit.children
            let wkN53 = wkXs53.size
            var wkI53 = 0
            while (wkHasNext(wkXs53, wkN53, wkI53)) {
                let exprValue = wkXs53[wkI53]
                if (walkChild(exprValue)) { return true }
                wkI53 += 1
            }
        }
        return false
    }

    private func walkTypeConvExprChildren(curNode: Node): Bool {
        if (let Some(typeConv) <- (curNode as TypeConvExpr)) {
            if (walkTypeOption(typeConv.typeNode)) { return true }
            if (walkExprOption(typeConv.expr)) { return true }
        }
        return false
    }

    private func walkSpawnExprChildren(curNode: Node): Bool {
        if (let Some(spawnExpr) <- (curNode as SpawnExpr)) {
            if (walkExprOption(spawnExpr.arg)) { return true }
            if (walkExprOption(spawnExpr.task)) { return true }
            if (let Some(futureObj) <- spawnExpr.futureObj) {
                if (walkChild(futureObj)) { return true }
            }
        }
        return false
    }

    private func walkSynchronizedExprChildren(curNode: Node, hasWalkedDesugar: Bool): Bool {
        if (let Some(sync) <- (curNode as SynchronizedExpr)) {
            if (walkExprOption(sync.mutex)) { return true }
            if (!hasWalkedDesugar || !walkExprDesugar || sync.desugarExpr.isNone()) {
                if (let Some(body) <- sync.body) {
                    if (walkChild(body)) { return true }
                }
            }
        }
        return false
    }

    private func walkRefTypeChildren(curNode: Node): Bool {
        if (let Some(refType) <- (curNode as RefType)) {
            if (walkTypeList(refType.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkParenTypeChildren(curNode: Node): Bool {
        if (let Some(parenType) <- (curNode as ParenType)) {
            if (walkTypeOption(parenType.innerType)) { return true }
        }
        return false
    }

    private func walkQualifiedTypeChildren(curNode: Node): Bool {
        if (let Some(qualified) <- (curNode as QualifiedType)) {
            if (walkTypeOption(qualified.baseType)) { return true }
            if (walkTypeList(qualified.GetTypeArgumentsOrNone())) { return true }
        }
        return false
    }

    private func walkOptionTypeChildren(curNode: Node): Bool {
        if (let Some(optionType) <- (curNode as OptionType)) {
            if (let Some(desugarType) <- optionType.desugarType) {
                if (walkChild(desugarType)) { return true }
            }
            if (walkTypeOption(optionType.componentType)) { return true }
        }
        return false
    }

    private func walkConstantTypeChildren(curNode: Node): Bool {
        if (let Some(constantType) <- (curNode as ConstantType)) {
            if (walkExprOption(constantType.constantExpr)) { return true }
        }
        return false
    }

    private func walkVarrayTypeChildren(curNode: Node): Bool {
        if (let Some(varrayType) <- (curNode as VArrayType)) {
            if (walkTypeOption(varrayType.typeArgument)) { return true }
            if (walkTypeOption(varrayType.constantType)) { return true }
        }
        return false
    }

    private func walkFuncTypeChildren(curNode: Node): Bool {
        if (let Some(funcType) <- (curNode as FuncType)) {
            let wkXs56 = funcType.paramTypes
            let wkN56 = wkXs56.size
            var wkI56 = 0
            while (wkHasNext(wkXs56, wkN56, wkI56)) {
                let ty = wkXs56[wkI56]
                if (walkChild(ty)) { return true }
                wkI56 += 1
            }
            if (walkTypeOption(funcType.retType)) { return true }
        }
        return false
    }

    private func walkTupleTypeChildren(curNode: Node): Bool {
        if (let Some(tupleType) <- (curNode as TupleType)) {
            let wkXs57 = tupleType.fieldTypes
            let wkN57 = wkXs57.size
            var wkI57 = 0
            while (wkHasNext(wkXs57, wkN57, wkI57)) {
                let ty = wkXs57[wkI57]
                if (walkChild(ty)) { return true }
                wkI57 += 1
            }
        }
        return false
    }

    private func walkGenericChildren(curNode: Node): Bool {
        if (let Some(generic) <- (curNode as Generic)) {
            let wkXs58 = generic.typeParameters
            let wkN58 = wkXs58.size
            var wkI58 = 0
            while (wkHasNext(wkXs58, wkN58, wkI58)) {
                let param = wkXs58[wkI58]
                if (walkChild(param)) { return true }
                wkI58 += 1
            }
            let wkXs59 = generic.genericConstraints
            let wkN59 = wkXs59.size
            var wkI59 = 0
            while (wkHasNext(wkXs59, wkN59, wkI59)) {
                let constraint = wkXs59[wkI59]
                if (walkChild(constraint)) { return true }
                wkI59 += 1
            }
        }
        return false
    }

    private func walkGenericConstraintChildren(curNode: Node): Bool {
        if (let Some(constraint) <- (curNode as GenericConstraint)) {
            if (let Some(refType) <- constraint.refType) {
                if (walkChild(refType)) { return true }
            }
            let wkXs60 = constraint.upperBounds
            let wkN60 = wkXs60.size
            var wkI60 = 0
            while (wkHasNext(wkXs60, wkN60, wkI60)) {
                let upperBound = wkXs60[wkI60]
                if (walkChild(upperBound)) { return true }
                wkI60 += 1
            }
        }
        return false
    }

    private func walkConstPatternChildren(curNode: Node): Bool {
        if (let Some(constPattern) <- (curNode as ConstPattern)) {
            if (walkExprOption(constPattern.literal)) { return true }
            if (let Some(callExpr) <- constPattern.operatorCallExpr) {
                if (walkChild(callExpr)) { return true }
            }
        }
        return false
    }

    private func walkVarPatternChildren(curNode: Node): Bool {
        if (let Some(varPattern) <- (curNode as VarPattern)) {
            if (let Some(decl) <- varPattern.varDecl) {
                if (walkChild(decl)) { return true }
            }
        }
        return false
    }

    private func walkTuplePatternChildren(curNode: Node): Bool {
        if (let Some(tuplePattern) <- (curNode as TuplePattern)) {
            let wkXs61 = tuplePattern.patterns
            let wkN61 = wkXs61.size
            var wkI61 = 0
            while (wkHasNext(wkXs61, wkN61, wkI61)) {
                let patternValue = wkXs61[wkI61]
                if (walkChild(patternValue)) { return true }
                wkI61 += 1
            }
        }
        return false
    }

    private func walkTypePatternChildren(curNode: Node): Bool {
        if (let Some(typePattern) <- (curNode as TypePattern)) {
            if (walkPatternOption(typePattern.pattern)) { return true }
            if (walkTypeOption(typePattern.typeNode)) { return true }
        }
        return false
    }

    private func walkEnumPatternChildren(curNode: Node): Bool {
        if (let Some(enumPattern) <- (curNode as EnumPattern)) {
            if (walkExprOption(enumPattern.constructor)) { return true }
            let wkXs62 = enumPattern.patterns
            let wkN62 = wkXs62.size
            var wkI62 = 0
            while (wkHasNext(wkXs62, wkN62, wkI62)) {
                let patternValue = wkXs62[wkI62]
                if (walkChild(patternValue)) { return true }
                wkI62 += 1
            }
        }
        return false
    }

    private func walkVarOrEnumPatternChildren(curNode: Node): Bool {
        if (let Some(varOrEnum) <- (curNode as VarOrEnumPattern)) {
            if (walkPatternOption(varOrEnum.pattern)) { return true }
        }
        return false
    }

    private func walkExceptTypePatternChildren(curNode: Node): Bool {
        if (let Some(exceptPattern) <- (curNode as ExceptTypePattern)) {
            if (walkPatternOption(exceptPattern.pattern)) { return true }
            let wkXs63 = exceptPattern.types
            let wkN63 = wkXs63.size
            var wkI63 = 0
            while (wkHasNext(wkXs63, wkN63, wkI63)) {
                let ty = wkXs63[wkI63]
                if (walkChild(ty)) { return true }
                wkI63 += 1
            }
        }
        return false
    }

    private func walkCommandTypePatternChildren(curNode: Node): Bool {
        if (let Some(commandPattern) <- (curNode as CommandTypePattern)) {
            if (walkPatternOption(commandPattern.pattern)) { return true }
            let wkXs64 = commandPattern.types
            let wkN64 = wkXs64.size
            var wkI64 = 0
            while (wkHasNext(wkXs64, wkN64, wkI64)) {
                let ty = wkXs64[wkI64]
                if (walkChild(ty)) { return true }
                wkI64 += 1
            }
        }
        return false
    }

    private func walkAnnotationChildren(curNode: Node): Bool {
        if (let Some(annotation) <- (curNode as Annotation)) {
            if (walkExprOption(annotation.baseExpr)) { return true }
            let wkXs65 = annotation.args
            let wkN65 = wkXs65.size
            var wkI65 = 0
            while (wkHasNext(wkXs65, wkN65, wkI65)) {
                let arg = wkXs65[wkI65]
                if (walkChild(arg)) { return true }
                wkI65 += 1
            }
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
