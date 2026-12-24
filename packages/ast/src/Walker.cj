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
    private var parallelForeignVisits: Option<HashSet<Int64>> = None
    private var localVisited: Option<HashSet<Int64>> = None

    public init(node: Node, visitPre!: Option<(Node) -> VisitAction> = None,
        visitPost!: Option<(Node) -> VisitAction> = None, walkExprDesugar!: Bool = true,
        localVisits!: Bool = false) {
        if (localVisits) { localVisited = Some(HashSet<Int64>()) }
        root = node
        id = GetNextWalkerID()
        this.visitPre = visitPre
        this.visitPost = visitPost
        this.walkExprDesugar = walkExprDesugar
    }

    public init(node: Node, walkerID: UInt32, visitPre!: Option<(Node) -> VisitAction> = None,
        visitPost!: Option<(Node) -> VisitAction> = None, walkExprDesugar!: Bool = true) {
        root = node
        id = walkerID
        this.visitPre = visitPre
        this.visitPost = visitPost
        this.walkExprDesugar = walkExprDesugar
    }

    public func Walk(): VisitAction {
        if (let Some(node) <- root) {
            return WalkNode(node)
        }
        return VisitAction.WALK_CHILDREN
    }

    public func WalkNode(curNode: Node): VisitAction {
        // Mirrors C++ Walker.cpp:44 `curNode->astKind != ASTKind::MODIFIER` (a trivial integer
        // compare). Matching on the constructor lowers to an O(1) tag check, whereas the
        // `ASTKind !=` operator routes through the linear ASTKindIndex match; this is hot because
        // it runs once per WalkNode on every node visit.
        let isModifier = match (curNode.astKind) {
            case ASTKind.MODIFIER => true
            case _ => false
        }
        if (let Some(visited) <- localVisited) {
            // Concurrent read-only walkers must not publish marks into their shared input.
            if (!isModifier && !visited.add(curNode.objectId)) { return VisitAction.WALK_CHILDREN }
        } else if (let Some(results) <- CurrentBodyResults()) {
            if (!isModifier) {
                let offset = results.Offset(curNode)
                if (offset >= 0) {
                    if (!results.MarkVisited(offset, id)) { return VisitAction.WALK_CHILDREN }
                } else if (results.IsFresh(curNode)) {
                    if (curNode.visitedByWalkerID == id) { return VisitAction.WALK_CHILDREN }
                    curNode.visitedByWalkerID = id
                } else {
                    if (parallelForeignVisits.isNone()) { parallelForeignVisits = Some(HashSet<Int64>()) }
                    if (!parallelForeignVisits.getOrThrow().add(curNode.objectId)) { return VisitAction.WALK_CHILDREN }
                }
            }
        } else {
            if (!isModifier && curNode.visitedByWalkerID == id) { return VisitAction.WALK_CHILDREN }
            curNode.visitedByWalkerID = id
        }

        var action = VisitAction.WALK_CHILDREN
        if (let Some(pre) <- visitPre) {
            action = pre(curNode)
        }
        if (action.isStopNow()) {
            return action
        }
        if (action.isWalkChildren()) {
            let childAction = WalkChildren(curNode)
            if (childAction.isStopNow()) {
                return childAction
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

    private func stopIf(action: VisitAction): Bool {
        return action.isStopNow()
    }

    private func walkExprOption(node: Option<Expr>): VisitAction {
        if (let Some(value) <- node) {
            return WalkNode(value)
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTypeOption(node: Option<Type>): VisitAction {
        if (let Some(value) <- node) {
            return WalkNode(value)
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPatternOption(node: Option<Pattern>): VisitAction {
        if (let Some(value) <- node) {
            return WalkNode(value)
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkOptionalList<T>(list: Option<ArrayList<T>>): VisitAction where T <: Node {
        if (let Some(nodes) <- list) {
            let size = nodes.size
            var index = 0
            while (wkHasNext(nodes, size, index)) {
                if (stopIf(WalkNode(nodes[index]))) { return VisitAction.STOP_NOW }
                index++
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMacroInvocation(invocation: MacroInvocation): VisitAction {
        if (let Some(decl) <- invocation.decl) {
            return WalkNode(decl)
        }
        return VisitAction.WALK_CHILDREN
    }

    public func WalkChildren(curNode: Node): VisitAction {
        // Base-class child walks mirror the leading Is<Expr>/Is<Decl> handling in C++ Walker.cpp:60-75.
        if (walkExprDesugar && (let Some(expr) <- (curNode as Expr))) {
            if (stopIf(walkExprOption(expr.desugarExpr))) { return VisitAction.STOP_NOW }
        } else if (let Some(decl) <- (curNode as Decl)) {
            if (stopIf(walkOptionalList(decl.GetAnnotationsOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(array) <- decl.annotationsArray) {
                if (stopIf(WalkNode(array))) { return VisitAction.STOP_NOW }
            }
        }

        // Per-kind child walks. Dispatch on the exact astKind (an O(1) jump) instead of the
        // former cascade of ~75 `node as XxxNode` dynamic casts, faithfully mirroring the C++
        // `switch (curNode->astKind)` in Walker.cpp:76-1204. The concrete-kind blocks below are
        // mutually exclusive on exact kind, so converting them to a single match changes neither
        // which children are walked nor their order.
        if (stopIf(WalkChildrenByKind(curNode))) { return VisitAction.STOP_NOW }
        return VisitAction.WALK_CHILDREN
    }

    // Keep every kind in its own method. The backend gives each arm's temporaries separate stack slots, so one
    // method holding all of them reserved about 17 KB for every nesting level of the walk, even for leaf kinds.
    private func WalkChildrenByKind(curNode: Node): VisitAction {
        match (curNode.astKind) {
            case ASTKind.FEATURES_SET => walkFeaturesSetChildren(curNode)
            case ASTKind.FEATURES_DIRECTIVE => walkFeaturesDirectiveChildren(curNode)
            case ASTKind.IMPORT_CONTENT => walkImportContentChildren(curNode)
            case ASTKind.IMPORT_SPEC => walkImportSpecChildren(curNode)
            case ASTKind.PACKAGE_SPEC => walkPackageSpecChildren(curNode)
            case ASTKind.PACKAGE => walkPackageChildren(curNode)
            case ASTKind.FILE => walkFileChildren(curNode)
            case ASTKind.ENUM_DECL => walkEnumDeclChildren(curNode)
            case ASTKind.TYPE_ALIAS_DECL => walkTypeAliasDeclChildren(curNode)
            case ASTKind.FUNC_PARAM_LIST => walkFuncParamListChildren(curNode)
            case ASTKind.FUNC_BODY => walkFuncBodyChildren(curNode)
            case ASTKind.FUNC_PARAM => walkFuncParamChildren(curNode)
            case ASTKind.FUNC_DECL => walkFuncDeclChildren(curNode)
            case ASTKind.MACRO_DECL => walkMacroDeclChildren(curNode)
            case ASTKind.MAIN_DECL => walkMainDeclChildren(curNode)
            case ASTKind.PRIMARY_CTOR_DECL => walkPrimaryCtorDeclChildren(curNode)
            case ASTKind.PROP_DECL => walkPropDeclChildren(curNode)
            case ASTKind.VAR_WITH_PATTERN_DECL => walkVarWithPatternDeclChildren(curNode)
            case ASTKind.VAR_DECL => walkVarDeclChildren(curNode)
            case ASTKind.CLASS_BODY => walkClassBodyChildren(curNode)
            case ASTKind.STRUCT_BODY => walkStructBodyChildren(curNode)
            case ASTKind.INTERFACE_BODY => walkInterfaceBodyChildren(curNode)
            case ASTKind.CLASS_DECL => walkClassDeclChildren(curNode)
            case ASTKind.STRUCT_DECL => walkStructDeclChildren(curNode)
            case ASTKind.INTERFACE_DECL => walkInterfaceDeclChildren(curNode)
            case ASTKind.EXTEND_DECL => walkExtendDeclChildren(curNode)
            case ASTKind.BLOCK => walkBlockChildren(curNode)
            case ASTKind.IF_EXPR => walkIfExprChildren(curNode)
            case ASTKind.LET_PATTERN_DESTRUCTOR => walkLetPatternDestructorChildren(curNode)
            case ASTKind.QUOTE_EXPR => walkQuoteExprChildren(curNode)
            case ASTKind.MATCH_CASE => walkMatchCaseChildren(curNode)
            case ASTKind.MATCH_CASE_OTHER => walkMatchCaseOtherChildren(curNode)
            case ASTKind.MATCH_EXPR => walkMatchExprChildren(curNode)
            case ASTKind.TRY_EXPR => walkTryExprChildren(curNode)
            case ASTKind.EXCLAVE_EXPR => walkExclaveExprChildren(curNode)
            case ASTKind.THROW_EXPR => walkThrowExprChildren(curNode)
            case ASTKind.PERFORM_EXPR => walkPerformExprChildren(curNode)
            case ASTKind.RESUME_EXPR => walkResumeExprChildren(curNode)
            case ASTKind.RETURN_EXPR => walkReturnExprChildren(curNode)
            case ASTKind.FOR_IN_EXPR => walkForInExprChildren(curNode)
            case ASTKind.WHILE_EXPR => walkWhileExprChildren(curNode)
            case ASTKind.DO_WHILE_EXPR => walkDoWhileExprChildren(curNode)
            case ASTKind.ASSIGN_EXPR => walkAssignExprChildren(curNode)
            case ASTKind.INC_OR_DEC_EXPR => walkIncOrDecExprChildren(curNode)
            case ASTKind.UNARY_EXPR => walkUnaryExprChildren(curNode)
            case ASTKind.BINARY_EXPR => walkBinaryExprChildren(curNode)
            case ASTKind.IS_EXPR => walkIsExprChildren(curNode)
            case ASTKind.AS_EXPR => walkAsExprChildren(curNode)
            case ASTKind.BUILTIN_DECL => walkBuiltinDeclChildren(curNode)
            case ASTKind.RANGE_EXPR => walkRangeExprChildren(curNode)
            case ASTKind.SUBSCRIPT_EXPR => walkSubscriptExprChildren(curNode)
            case ASTKind.INTERPOLATION_EXPR => walkInterpolationExprChildren(curNode)
            case ASTKind.STR_INTERPOLATION_EXPR => walkStrInterpolationExprChildren(curNode)
            case ASTKind.LIT_CONST_EXPR => walkLitConstExprChildren(curNode)
            case ASTKind.FUNC_ARG => walkFuncArgChildren(curNode)
            case ASTKind.CALL_EXPR => walkCallExprChildren(curNode)
            case ASTKind.MEMBER_ACCESS => walkMemberAccessChildren(curNode)
            case ASTKind.REF_EXPR => walkRefExprChildren(curNode)
            case ASTKind.PAREN_EXPR => walkParenExprChildren(curNode)
            case ASTKind.LAMBDA_EXPR => walkLambdaExprChildren(curNode)
            case ASTKind.IF_AVAILABLE_EXPR => walkIfAvailableExprChildren(curNode)
            case ASTKind.TRAIL_CLOSURE_EXPR => walkTrailClosureExprChildren(curNode)
            case ASTKind.OPTIONAL_EXPR => walkOptionalExprChildren(curNode)
            case ASTKind.OPTIONAL_CHAIN_EXPR => walkOptionalChainExprChildren(curNode)
            case ASTKind.ARRAY_LIT => walkArrayLitChildren(curNode)
            case ASTKind.ARRAY_EXPR => walkArrayExprChildren(curNode)
            case ASTKind.POINTER_EXPR => walkPointerExprChildren(curNode)
            case ASTKind.TUPLE_LIT => walkTupleLitChildren(curNode)
            case ASTKind.TYPE_CONV_EXPR => walkTypeConvExprChildren(curNode)
            case ASTKind.SPAWN_EXPR => walkSpawnExprChildren(curNode)
            case ASTKind.SYNCHRONIZED_EXPR => walkSynchronizedExprChildren(curNode)
            case ASTKind.REF_TYPE => walkRefTypeChildren(curNode)
            case ASTKind.PAREN_TYPE => walkParenTypeChildren(curNode)
            case ASTKind.QUALIFIED_TYPE => walkQualifiedTypeChildren(curNode)
            case ASTKind.OPTION_TYPE => walkOptionTypeChildren(curNode)
            case ASTKind.CONSTANT_TYPE => walkConstantTypeChildren(curNode)
            case ASTKind.VARRAY_TYPE => walkVarrayTypeChildren(curNode)
            case ASTKind.FUNC_TYPE => walkFuncTypeChildren(curNode)
            case ASTKind.TUPLE_TYPE => walkTupleTypeChildren(curNode)
            case ASTKind.GENERIC => walkGenericChildren(curNode)
            case ASTKind.GENERIC_CONSTRAINT => walkGenericConstraintChildren(curNode)
            case ASTKind.CONST_PATTERN => walkConstPatternChildren(curNode)
            case ASTKind.VAR_PATTERN => walkVarPatternChildren(curNode)
            case ASTKind.TUPLE_PATTERN => walkTuplePatternChildren(curNode)
            case ASTKind.TYPE_PATTERN => walkTypePatternChildren(curNode)
            case ASTKind.ENUM_PATTERN => walkEnumPatternChildren(curNode)
            case ASTKind.VAR_OR_ENUM_PATTERN => walkVarOrEnumPatternChildren(curNode)
            case ASTKind.EXCEPT_TYPE_PATTERN => walkExceptTypePatternChildren(curNode)
            case ASTKind.COMMAND_TYPE_PATTERN => walkCommandTypePatternChildren(curNode)
            case ASTKind.ANNOTATION => walkAnnotationChildren(curNode)
            case ASTKind.MACRO_EXPAND_EXPR => walkMacroExpandExprChildren(curNode)
            case ASTKind.MACRO_EXPAND_DECL => walkMacroExpandDeclChildren(curNode)
            case ASTKind.MACRO_EXPAND_PARAM => walkMacroExpandParamChildren(curNode)
            case _ => VisitAction.WALK_CHILDREN
        }
    }

    private func walkFeaturesSetChildren(curNode: Node): VisitAction {
        if (let Some(featureSet) <- (curNode as FeaturesSet)) {
            let wkXs2 = featureSet.content
            let wkN2 = wkXs2.size
            var wkI2 = 0
            while (wkHasNext(wkXs2, wkN2, wkI2)) {
                let feature = wkXs2[wkI2]
                if (stopIf(WalkNode(feature))) { return VisitAction.STOP_NOW }
                wkI2 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFeaturesDirectiveChildren(curNode: Node): VisitAction {
        if (let Some(features) <- (curNode as FeaturesDirective)) {
            let wkXs3 = features.annotations
            let wkN3 = wkXs3.size
            var wkI3 = 0
            while (wkHasNext(wkXs3, wkN3, wkI3)) {
                let annotation = wkXs3[wkI3]
                if (stopIf(WalkNode(annotation))) { return VisitAction.STOP_NOW }
                wkI3 += 1
            }
            if (let Some(set) <- features.featuresSet) {
                if (stopIf(WalkNode(set))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkImportContentChildren(curNode: Node): VisitAction {
        if (let Some(content) <- (curNode as ImportContent)) {
            let wkXs4 = content.items
            let wkN4 = wkXs4.size
            var wkI4 = 0
            while (wkHasNext(wkXs4, wkN4, wkI4)) {
                let item = wkXs4[wkI4]
                if (stopIf(WalkNode(item))) { return VisitAction.STOP_NOW }
                wkI4 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkImportSpecChildren(curNode: Node): VisitAction {
        if (let Some(importSpec) <- (curNode as ImportSpec)) {
            if (let Some(modifier) <- importSpec.modifier) {
                if (stopIf(WalkNode(modifier))) { return VisitAction.STOP_NOW }
            }
            if (stopIf(WalkNode(importSpec.content))) { return VisitAction.STOP_NOW }
            let wkXs5 = importSpec.annotations
            let wkN5 = wkXs5.size
            var wkI5 = 0
            while (wkHasNext(wkXs5, wkN5, wkI5)) {
                let annotation = wkXs5[wkI5]
                if (stopIf(WalkNode(annotation))) { return VisitAction.STOP_NOW }
                wkI5 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPackageSpecChildren(curNode: Node): VisitAction {
        if (let Some(packageSpec) <- (curNode as PackageSpec)) {
            if (let Some(modifier) <- packageSpec.modifier) {
                if (stopIf(WalkNode(modifier))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPackageChildren(curNode: Node): VisitAction {
        if (let Some(pkg) <- (curNode as Package)) {
            let wkXs6 = pkg.genericInstantiatedDecls
            let wkN6 = wkXs6.size
            var wkI6 = 0
            while (wkHasNext(wkXs6, wkN6, wkI6)) {
                let decl = wkXs6[wkI6]
                if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }
                wkI6 += 1
            }
            let wkXs7 = pkg.files
            let wkN7 = wkXs7.size
            var wkI7 = 0
            while (wkHasNext(wkXs7, wkN7, wkI7)) {
                let file = wkXs7[wkI7]
                if (stopIf(WalkNode(file))) { return VisitAction.STOP_NOW }
                wkI7 += 1
            }
            let wkXs8 = pkg.srcImportedNonGenericDecls
            let wkN8 = wkXs8.size
            var wkI8 = 0
            while (wkHasNext(wkXs8, wkN8, wkI8)) {
                let decl = wkXs8[wkI8]
                if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }
                wkI8 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFileChildren(curNode: Node): VisitAction {
        if (let Some(file) <- (curNode as File)) {
            if (let Some(feature) <- file.feature) {
                if (stopIf(WalkNode(feature))) { return VisitAction.STOP_NOW }
            }
            if (let Some(pkgSpec) <- file.packageSpec) {
                if (stopIf(WalkNode(pkgSpec))) { return VisitAction.STOP_NOW }
            }
            let wkXs9 = file.imports
            let wkN9 = wkXs9.size
            var wkI9 = 0
            while (wkHasNext(wkXs9, wkN9, wkI9)) {
                let importSpec = wkXs9[wkI9]
                if (stopIf(WalkNode(importSpec))) { return VisitAction.STOP_NOW }
                wkI9 += 1
            }
            let wkXs10 = file.exportedInternalDecls
            let wkN10 = wkXs10.size
            var wkI10 = 0
            while (wkHasNext(wkXs10, wkN10, wkI10)) {
                let decl = wkXs10[wkI10]
                if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }
                wkI10 += 1
            }
            let wkXs11 = file.decls
            let wkN11 = wkXs11.size
            var wkI11 = 0
            while (wkHasNext(wkXs11, wkN11, wkI11)) {
                let decl = wkXs11[wkI11]
                if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }
                wkI11 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkEnumDeclChildren(curNode: Node): VisitAction {
        if (let Some(enumDecl) <- (curNode as EnumDecl)) {
            if (let Some(generic) <- enumDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs12 = enumDecl.inheritedTypes
            let wkN12 = wkXs12.size
            var wkI12 = 0
            while (wkHasNext(wkXs12, wkN12, wkI12)) {
                let ty = wkXs12[wkI12]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI12 += 1
            }
            let wkXs13 = enumDecl.constructors
            let wkN13 = wkXs13.size
            var wkI13 = 0
            while (wkHasNext(wkXs13, wkN13, wkI13)) {
                let constructor = wkXs13[wkI13]
                if (stopIf(WalkNode(constructor))) { return VisitAction.STOP_NOW }
                wkI13 += 1
            }
            let wkXs14 = enumDecl.members
            let wkN14 = wkXs14.size
            var wkI14 = 0
            while (wkHasNext(wkXs14, wkN14, wkI14)) {
                let member = wkXs14[wkI14]
                if (stopIf(WalkNode(member))) { return VisitAction.STOP_NOW }
                wkI14 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTypeAliasDeclChildren(curNode: Node): VisitAction {
        if (let Some(typeAlias) <- (curNode as TypeAliasDecl)) {
            if (let Some(generic) <- typeAlias.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            if (stopIf(walkTypeOption(typeAlias.typeNode))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncParamListChildren(curNode: Node): VisitAction {
        if (let Some(paramList) <- (curNode as FuncParamList)) {
            let wkXs15 = paramList.params
            let wkN15 = wkXs15.size
            var wkI15 = 0
            while (wkHasNext(wkXs15, wkN15, wkI15)) {
                let param = wkXs15[wkI15]
                if (stopIf(WalkNode(param))) { return VisitAction.STOP_NOW }
                wkI15 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncBodyChildren(curNode: Node): VisitAction {
        if (let Some(funcBody) <- (curNode as FuncBody)) {
            if (let Some(generic) <- funcBody.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs16 = funcBody.paramLists
            let wkN16 = wkXs16.size
            var wkI16 = 0
            while (wkHasNext(wkXs16, wkN16, wkI16)) {
                let params = wkXs16[wkI16]
                if (stopIf(WalkNode(params))) { return VisitAction.STOP_NOW }
                wkI16 += 1
            }
            if (stopIf(walkTypeOption(funcBody.retType))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- funcBody.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncParamChildren(curNode: Node): VisitAction {
        if (let Some(funcParam) <- (curNode as FuncParam)) {
            if (stopIf(walkTypeOption(funcParam.typeNode))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(funcParam.assignment))) { return VisitAction.STOP_NOW }
            if (let Some(desugarDecl) <- funcParam.desugarDecl) {
                if (stopIf(WalkNode(desugarDecl))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncDeclChildren(curNode: Node): VisitAction {
        if (let Some(funcDecl) <- (curNode as FuncDecl)) {
            if (stopIf(walkOptionalList(funcDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- funcDecl.funcBody) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMacroDeclChildren(curNode: Node): VisitAction {
        if (let Some(macroDecl) <- (curNode as MacroDecl)) {
            if (stopIf(walkOptionalList(macroDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                if (stopIf(WalkNode(desugarDecl))) { return VisitAction.STOP_NOW }
            } else if (let Some(body) <- macroDecl.funcBody) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMainDeclChildren(curNode: Node): VisitAction {
        if (let Some(mainDecl) <- (curNode as MainDecl)) {
            if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                if (stopIf(WalkNode(desugarDecl))) { return VisitAction.STOP_NOW }
            } else if (let Some(body) <- mainDecl.funcBody) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPrimaryCtorDeclChildren(curNode: Node): VisitAction {
        if (let Some(primaryCtor) <- (curNode as PrimaryCtorDecl)) {
            if (stopIf(walkOptionalList(primaryCtor.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- primaryCtor.funcBody) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPropDeclChildren(curNode: Node): VisitAction {
        if (let Some(propDecl) <- (curNode as PropDecl)) {
            if (stopIf(walkOptionalList(propDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(propDecl.typeNode))) { return VisitAction.STOP_NOW }
            let wkXs21 = propDecl.getters
            let wkN21 = wkXs21.size
            var wkI21 = 0
            while (wkHasNext(wkXs21, wkN21, wkI21)) {
                let getter = wkXs21[wkI21]
                if (stopIf(WalkNode(getter))) { return VisitAction.STOP_NOW }
                wkI21 += 1
            }
            let wkXs22 = propDecl.setters
            let wkN22 = wkXs22.size
            var wkI22 = 0
            while (wkHasNext(wkXs22, wkN22, wkI22)) {
                let setter = wkXs22[wkI22]
                if (stopIf(WalkNode(setter))) { return VisitAction.STOP_NOW }
                wkI22 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkVarWithPatternDeclChildren(curNode: Node): VisitAction {
        if (let Some(varWithPattern) <- (curNode as VarWithPatternDecl)) {
            if (stopIf(walkPatternOption(varWithPattern.irrefutablePattern))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(varWithPattern.typeNode))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(varWithPattern.initializer))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkVarDeclChildren(curNode: Node): VisitAction {
        if (let Some(varDecl) <- (curNode as VarDecl)) {
            if (stopIf(walkOptionalList(varDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(varDecl.typeNode))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(varDecl.initializer))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkClassBodyChildren(curNode: Node): VisitAction {
        if (let Some(body) <- (curNode as ClassBody)) {
            let wkXs24 = body.decls
            let wkN24 = wkXs24.size
            var wkI24 = 0
            while (wkHasNext(wkXs24, wkN24, wkI24)) { let decl = wkXs24[wkI24]; if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }; wkI24 += 1 }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkStructBodyChildren(curNode: Node): VisitAction {
        if (let Some(body) <- (curNode as StructBody)) {
            let wkXs25 = body.decls
            let wkN25 = wkXs25.size
            var wkI25 = 0
            while (wkHasNext(wkXs25, wkN25, wkI25)) { let decl = wkXs25[wkI25]; if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }; wkI25 += 1 }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkInterfaceBodyChildren(curNode: Node): VisitAction {
        if (let Some(body) <- (curNode as InterfaceBody)) {
            let wkXs26 = body.decls
            let wkN26 = wkXs26.size
            var wkI26 = 0
            while (wkHasNext(wkXs26, wkN26, wkI26)) { let decl = wkXs26[wkI26]; if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }; wkI26 += 1 }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkClassDeclChildren(curNode: Node): VisitAction {
        if (let Some(classDecl) <- (curNode as ClassDecl)) {
            if (stopIf(walkOptionalList(classDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(generic) <- classDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs28 = classDecl.inheritedTypes
            let wkN28 = wkXs28.size
            var wkI28 = 0
            while (wkHasNext(wkXs28, wkN28, wkI28)) {
                let ty = wkXs28[wkI28]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI28 += 1
            }
            if (let Some(body) <- classDecl.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkStructDeclChildren(curNode: Node): VisitAction {
        if (let Some(structDecl) <- (curNode as StructDecl)) {
            if (stopIf(walkOptionalList(structDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(generic) <- structDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs30 = structDecl.inheritedTypes
            let wkN30 = wkXs30.size
            var wkI30 = 0
            while (wkHasNext(wkXs30, wkN30, wkI30)) {
                let ty = wkXs30[wkI30]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI30 += 1
            }
            if (let Some(body) <- structDecl.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkInterfaceDeclChildren(curNode: Node): VisitAction {
        if (let Some(interfaceDecl) <- (curNode as InterfaceDecl)) {
            if (stopIf(walkOptionalList(interfaceDecl.GetModifiersOrNone()))) { return VisitAction.STOP_NOW }
            if (let Some(generic) <- interfaceDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs32 = interfaceDecl.inheritedTypes
            let wkN32 = wkXs32.size
            var wkI32 = 0
            while (wkHasNext(wkXs32, wkN32, wkI32)) {
                let ty = wkXs32[wkI32]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI32 += 1
            }
            if (let Some(body) <- interfaceDecl.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkExtendDeclChildren(curNode: Node): VisitAction {
        if (let Some(extendDecl) <- (curNode as ExtendDecl)) {
            if (stopIf(walkTypeOption(extendDecl.extendedType))) { return VisitAction.STOP_NOW }
            let wkXs33 = extendDecl.inheritedTypes
            let wkN33 = wkXs33.size
            var wkI33 = 0
            while (wkHasNext(wkXs33, wkN33, wkI33)) {
                let ty = wkXs33[wkI33]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI33 += 1
            }
            if (let Some(generic) <- extendDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
            let wkXs34 = extendDecl.members
            let wkN34 = wkXs34.size
            var wkI34 = 0
            while (wkHasNext(wkXs34, wkN34, wkI34)) {
                let memberDecl = wkXs34[wkI34]
                if (stopIf(WalkNode(memberDecl))) { return VisitAction.STOP_NOW }
                wkI34 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkBlockChildren(curNode: Node): VisitAction {
        if (let Some(block) <- (curNode as Block)) {
            let wkXs35 = block.body
            let wkN35 = wkXs35.size
            var wkI35 = 0
            while (wkHasNext(wkXs35, wkN35, wkI35)) {
                let node = wkXs35[wkI35]
                if (stopIf(WalkNode(node))) { return VisitAction.STOP_NOW }
                wkI35 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkIfExprChildren(curNode: Node): VisitAction {
        if (let Some(ifExpr) <- (curNode as IfExpr)) {
            if (stopIf(walkExprOption(ifExpr.condExpr))) { return VisitAction.STOP_NOW }
            if (let Some(thenBody) <- ifExpr.thenBody) {
                if (stopIf(WalkNode(thenBody))) { return VisitAction.STOP_NOW }
            }
            if (ifExpr.hasElse) {
                if (stopIf(walkExprOption(ifExpr.elseBody))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkLetPatternDestructorChildren(curNode: Node): VisitAction {
        if (let Some(letPattern) <- (curNode as LetPatternDestructor)) {
            let wkXs36 = letPattern.patterns
            let wkN36 = wkXs36.size
            var wkI36 = 0
            while (wkHasNext(wkXs36, wkN36, wkI36)) {
                let patternValue = wkXs36[wkI36]
                if (stopIf(WalkNode(patternValue))) { return VisitAction.STOP_NOW }
                wkI36 += 1
            }
            if (stopIf(walkExprOption(letPattern.initializer))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkQuoteExprChildren(curNode: Node): VisitAction {
        if (let Some(quoteExpr) <- (curNode as QuoteExpr)) {
            let wkXs37 = quoteExpr.exprs
            let wkN37 = wkXs37.size
            var wkI37 = 0
            while (wkHasNext(wkXs37, wkN37, wkI37)) {
                let exprValue = wkXs37[wkI37]
                if (stopIf(WalkNode(exprValue))) { return VisitAction.STOP_NOW }
                wkI37 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMatchCaseChildren(curNode: Node): VisitAction {
        if (let Some(matchCase) <- (curNode as MatchCase)) {
            let wkXs38 = matchCase.patterns
            let wkN38 = wkXs38.size
            var wkI38 = 0
            while (wkHasNext(wkXs38, wkN38, wkI38)) {
                let patternValue = wkXs38[wkI38]
                if (stopIf(WalkNode(patternValue))) { return VisitAction.STOP_NOW }
                wkI38 += 1
            }
            if (stopIf(walkExprOption(matchCase.patternGuard))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- matchCase.exprOrDecls) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMatchCaseOtherChildren(curNode: Node): VisitAction {
        if (let Some(other) <- (curNode as MatchCaseOther)) {
            if (stopIf(walkExprOption(other.matchExpr))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- other.exprOrDecls) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMatchExprChildren(curNode: Node): VisitAction {
        if (let Some(matchExpr) <- (curNode as MatchExpr)) {
            if (matchExpr.matchMode) {
                if (stopIf(walkExprOption(matchExpr.selector))) { return VisitAction.STOP_NOW }
                let wkXs39 = matchExpr.matchCases
                let wkN39 = wkXs39.size
                var wkI39 = 0
                while (wkHasNext(wkXs39, wkN39, wkI39)) {
                    let matchCase = wkXs39[wkI39]
                    if (stopIf(WalkNode(matchCase))) { return VisitAction.STOP_NOW }
                    wkI39 += 1
                }
            } else {
                let wkXs40 = matchExpr.matchCaseOthers
                let wkN40 = wkXs40.size
                var wkI40 = 0
                while (wkHasNext(wkXs40, wkN40, wkI40)) {
                    let other = wkXs40[wkI40]
                    if (stopIf(WalkNode(other))) { return VisitAction.STOP_NOW }
                    wkI40 += 1
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTryExprChildren(curNode: Node): VisitAction {
        if (let Some(tryExpr) <- (curNode as TryExpr)) {
            let wkXs41 = tryExpr.resourceSpec
            let wkN41 = wkXs41.size
            var wkI41 = 0
            while (wkHasNext(wkXs41, wkN41, wkI41)) {
                let resource = wkXs41[wkI41]
                if (stopIf(WalkNode(resource))) { return VisitAction.STOP_NOW }
                wkI41 += 1
            }
            if (let Some(blockValue) <- tryExpr.tryBlock) {
                if (stopIf(WalkNode(blockValue))) { return VisitAction.STOP_NOW }
            }
            let wkXs42 = tryExpr.catchPatterns
            let wkN42 = wkXs42.size
            var wkI42 = 0
            while (wkHasNext(wkXs42, wkN42, wkI42)) {
                let patternValue = wkXs42[wkI42]
                if (stopIf(WalkNode(patternValue))) { return VisitAction.STOP_NOW }
                wkI42 += 1
            }
            let wkXs43 = tryExpr.catchBlocks
            let wkN43 = wkXs43.size
            var wkI43 = 0
            while (wkHasNext(wkXs43, wkN43, wkI43)) {
                let blockValue = wkXs43[wkI43]
                if (stopIf(WalkNode(blockValue))) { return VisitAction.STOP_NOW }
                wkI43 += 1
            }
            if (!walkExprDesugar || tryExpr.desugarExpr.isNone()) {
                let wkXs44 = tryExpr.handlers
                let wkN44 = wkXs44.size
                var wkI44 = 0
                while (wkHasNext(wkXs44, wkN44, wkI44)) {
                    let handler = wkXs44[wkI44]
                    if (stopIf(walkPatternOption(handler.commandPattern))) { return VisitAction.STOP_NOW }
                    if (let Some(blockValue) <- handler.block) {
                        if (stopIf(WalkNode(blockValue))) { return VisitAction.STOP_NOW }
                    }
                    if (let Some(lambda) <- handler.desugaredLambda) {
                        if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
                    }
                    wkI44 += 1
                }
            }
            if (let Some(blockValue) <- tryExpr.finallyBlock) {
                if (stopIf(WalkNode(blockValue))) { return VisitAction.STOP_NOW }
            }
            if (let Some(lambda) <- tryExpr.tryLambda) {
                if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
            }
            if (let Some(lambda) <- tryExpr.finallyLambda) {
                if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkExclaveExprChildren(curNode: Node): VisitAction {
        if ((let Some(ex) <- (curNode as ExclaveExpr)) && (let Some(block) <- ex.body)) {
            if (stopIf(WalkNode(block))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkThrowExprChildren(curNode: Node): VisitAction {
        if (let Some(throwExpr) <- (curNode as ThrowExpr)) {
            if (stopIf(walkExprOption(throwExpr.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPerformExprChildren(curNode: Node): VisitAction {
        if (let Some(performExpr) <- (curNode as PerformExpr)) {
            if (stopIf(walkExprOption(performExpr.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkResumeExprChildren(curNode: Node): VisitAction {
        if (let Some(resumeExpr) <- (curNode as ResumeExpr)) {
            if (stopIf(walkExprOption(resumeExpr.withExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(resumeExpr.throwingExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkReturnExprChildren(curNode: Node): VisitAction {
        if (let Some(returnExpr) <- (curNode as ReturnExpr)) {
            if (!walkExprDesugar || returnExpr.desugarExpr.isNone()) {
                if (stopIf(walkExprOption(returnExpr.expr))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkForInExprChildren(curNode: Node): VisitAction {
        if (let Some(forIn) <- (curNode as ForInExpr)) {
            if (stopIf(walkPatternOption(forIn.pattern))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(forIn.inExpression))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(forIn.patternGuard))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- forIn.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkWhileExprChildren(curNode: Node): VisitAction {
        if (let Some(whileExpr) <- (curNode as WhileExpr)) {
            if (stopIf(walkExprOption(whileExpr.condExpr))) { return VisitAction.STOP_NOW }
            if (let Some(body) <- whileExpr.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkDoWhileExprChildren(curNode: Node): VisitAction {
        if (let Some(doWhile) <- (curNode as DoWhileExpr)) {
            if (let Some(body) <- doWhile.body) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
            if (stopIf(walkExprOption(doWhile.condExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkAssignExprChildren(curNode: Node): VisitAction {
        if (let Some(assign) <- (curNode as AssignExpr)) {
            // Tuple assignment is lowered before Sema and type-checks the source
            // operands separately from the copies in its generated block.
            if (walkExprDesugar && (let Some(desugar) <- assign.desugarExpr) && !(desugar is Block)) {
                return VisitAction.WALK_CHILDREN
            }
            if (stopIf(walkExprOption(assign.leftValue))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(assign.rightExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkIncOrDecExprChildren(curNode: Node): VisitAction {
        if (let Some(incOrDec) <- (curNode as IncOrDecExpr)) {
            if (stopIf(walkExprOption(incOrDec.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkUnaryExprChildren(curNode: Node): VisitAction {
        if (let Some(unary) <- (curNode as UnaryExpr)) {
            if (walkExprDesugar && unary.desugarExpr.isSome()) { return VisitAction.WALK_CHILDREN }
            if (stopIf(walkExprOption(unary.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkBinaryExprChildren(curNode: Node): VisitAction {
        if (let Some(binary) <- (curNode as BinaryExpr)) {
            if (walkExprDesugar && binary.desugarExpr.isSome()) { return VisitAction.WALK_CHILDREN }
            if (stopIf(walkExprOption(binary.leftExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(binary.rightExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkIsExprChildren(curNode: Node): VisitAction {
        if (let Some(isExpr) <- (curNode as IsExpr)) {
            if (stopIf(walkExprOption(isExpr.leftExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(isExpr.isType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkAsExprChildren(curNode: Node): VisitAction {
        if (let Some(asExpr) <- (curNode as AsExpr)) {
            if (stopIf(walkExprOption(asExpr.leftExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(asExpr.asType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkBuiltinDeclChildren(curNode: Node): VisitAction {
        if (let Some(builtinDecl) <- (curNode as BuiltInDecl)) {
            if (let Some(generic) <- builtinDecl.generic) {
                if (stopIf(WalkNode(generic))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkRangeExprChildren(curNode: Node): VisitAction {
        if (let Some(range) <- (curNode as RangeExpr)) {
            if (stopIf(walkExprOption(range.startExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(range.stopExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(range.stepExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkSubscriptExprChildren(curNode: Node): VisitAction {
        if (let Some(subscript) <- (curNode as SubscriptExpr)) {
            if (walkExprDesugar && subscript.desugarExpr.isSome()) { return VisitAction.WALK_CHILDREN }
            if (stopIf(walkExprOption(subscript.baseExpr))) { return VisitAction.STOP_NOW }
            let wkXs45 = subscript.indexExprs
            let wkN45 = wkXs45.size
            var wkI45 = 0
            while (wkHasNext(wkXs45, wkN45, wkI45)) {
                let exprValue = wkXs45[wkI45]
                if (stopIf(WalkNode(exprValue))) { return VisitAction.STOP_NOW }
                wkI45 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkInterpolationExprChildren(curNode: Node): VisitAction {
        if (let Some(interpolation) <- (curNode as InterpolationExpr)) {
            if (let Some(blockValue) <- interpolation.block) {
                if (stopIf(WalkNode(blockValue))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkStrInterpolationExprChildren(curNode: Node): VisitAction {
        if (let Some(strInterpolation) <- (curNode as StrInterpolationExpr)) {
            let wkXs46 = strInterpolation.strPartExprs
            let wkN46 = wkXs46.size
            var wkI46 = 0
            while (wkHasNext(wkXs46, wkN46, wkI46)) {
                let exprValue = wkXs46[wkI46]
                if (stopIf(WalkNode(exprValue))) { return VisitAction.STOP_NOW }
                wkI46 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkLitConstExprChildren(curNode: Node): VisitAction {
        if (let Some(lit) <- (curNode as LitConstExpr)) {
            if (let Some(refType) <- lit.ref) {
                if (stopIf(WalkNode(refType))) { return VisitAction.STOP_NOW }
            }
            if (!walkExprDesugar || lit.desugarExpr.isNone()) {
                if (let Some(siExpr) <- lit.siExpr) {
                    if (stopIf(WalkNode(siExpr))) { return VisitAction.STOP_NOW }
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncArgChildren(curNode: Node): VisitAction {
        if (let Some(arg) <- (curNode as FuncArg)) {
            if (stopIf(walkExprOption(arg.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkCallExprChildren(curNode: Node): VisitAction {
        if (let Some(call) <- (curNode as CallExpr)) {
            if (walkExprDesugar && (let Some(desugar) <- call.desugarExpr)) {
                // Builtin rewrites carry the argument values. The callee still carries the
                // spelled type or alias, which is also used for unused-import diagnostics.
                if (desugar is ArrayExpr || desugar is PointerExpr || desugar is TypeConvExpr) {
                    return walkExprOption(call.baseFunc)
                }
                return VisitAction.WALK_CHILDREN
            }
            if (stopIf(walkExprOption(call.baseFunc))) { return VisitAction.STOP_NOW }
            if (walkExprDesugar && (let Some(desugarArgs) <- call.desugarArgs)) {
                let wkXs47 = desugarArgs
                let wkN47 = wkXs47.size
                var wkI47 = 0
                while (wkHasNext(wkXs47, wkN47, wkI47)) {
                    let arg = wkXs47[wkI47]
                    if (let Some(value) <- arg) {
                        if (stopIf(WalkNode(value))) { return VisitAction.STOP_NOW }
                    }
                    wkI47 += 1
                }
            } else {
                let wkXs48 = call.args
                let wkN48 = wkXs48.size
                var wkI48 = 0
                while (wkHasNext(wkXs48, wkN48, wkI48)) {
                    let arg = wkXs48[wkI48]
                    if (stopIf(WalkNode(arg))) { return VisitAction.STOP_NOW }
                    wkI48 += 1
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMemberAccessChildren(curNode: Node): VisitAction {
        if (let Some(member) <- (curNode as MemberAccess)) {
            if (stopIf(walkExprOption(member.baseExpr))) { return VisitAction.STOP_NOW }
            if (stopIf(walkOptionalList(member.GetTypeArgumentsOrNone()))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkRefExprChildren(curNode: Node): VisitAction {
        if (let Some(refExpr) <- (curNode as RefExpr)) {
            if (walkExprDesugar && refExpr.desugarExpr.isSome()) { return VisitAction.WALK_CHILDREN }
            if (stopIf(walkOptionalList(refExpr.GetTypeArgumentsOrNone()))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkParenExprChildren(curNode: Node): VisitAction {
        if (let Some(parenExpr) <- (curNode as ParenExpr)) {
            if (stopIf(walkExprOption(parenExpr.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkLambdaExprChildren(curNode: Node): VisitAction {
        if (let Some(lambda) <- (curNode as LambdaExpr)) {
            if (let Some(body) <- lambda.funcBody) {
                if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkIfAvailableExprChildren(curNode: Node): VisitAction {
        if (let Some(ifAvailable) <- (curNode as IfAvailableExpr)) {
            if (let Some(arg) <- ifAvailable.GetArg()) {
                if (stopIf(WalkNode(arg))) { return VisitAction.STOP_NOW }
            }
            if (let Some(lambda) <- ifAvailable.GetLambda1()) {
                if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
            }
            if (let Some(lambda) <- ifAvailable.GetLambda2()) {
                if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTrailClosureExprChildren(curNode: Node): VisitAction {
        if (let Some(trailing) <- (curNode as TrailingClosureExpr)) {
            if (stopIf(walkExprOption(trailing.expr))) { return VisitAction.STOP_NOW }
            if (let Some(lambda) <- trailing.lambda) {
                if (stopIf(WalkNode(lambda))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkOptionalExprChildren(curNode: Node): VisitAction {
        if (let Some(optional) <- (curNode as OptionalExpr)) {
            if (stopIf(walkExprOption(optional.baseExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkOptionalChainExprChildren(curNode: Node): VisitAction {
        if (let Some(chain) <- (curNode as OptionalChainExpr)) {
            if (!walkExprDesugar || chain.desugarExpr.isNone()) {
                if (stopIf(walkExprOption(chain.expr))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkArrayLitChildren(curNode: Node): VisitAction {
        if (let Some(arrayLit) <- (curNode as ArrayLit)) {
            let wkXs51 = arrayLit.children
            let wkN51 = wkXs51.size
            var wkI51 = 0
            while (wkHasNext(wkXs51, wkN51, wkI51)) {
                let exprValue = wkXs51[wkI51]
                if (stopIf(WalkNode(exprValue))) { return VisitAction.STOP_NOW }
                wkI51 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkArrayExprChildren(curNode: Node): VisitAction {
        if (let Some(arrayExpr) <- (curNode as ArrayExpr)) {
            if (stopIf(walkTypeOption(arrayExpr.typeNode))) { return VisitAction.STOP_NOW }
            let wkXs52 = arrayExpr.args
            let wkN52 = wkXs52.size
            var wkI52 = 0
            while (wkHasNext(wkXs52, wkN52, wkI52)) {
                let arg = wkXs52[wkI52]
                if (stopIf(WalkNode(arg))) { return VisitAction.STOP_NOW }
                wkI52 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkPointerExprChildren(curNode: Node): VisitAction {
        if (let Some(pointer) <- (curNode as PointerExpr)) {
            if (stopIf(walkTypeOption(pointer.typeNode))) { return VisitAction.STOP_NOW }
            if (let Some(argValue) <- pointer.arg) {
                if (stopIf(WalkNode(argValue))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTupleLitChildren(curNode: Node): VisitAction {
        if (let Some(tupleLit) <- (curNode as TupleLit)) {
            let wkXs53 = tupleLit.children
            let wkN53 = wkXs53.size
            var wkI53 = 0
            while (wkHasNext(wkXs53, wkN53, wkI53)) {
                let exprValue = wkXs53[wkI53]
                if (stopIf(WalkNode(exprValue))) { return VisitAction.STOP_NOW }
                wkI53 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTypeConvExprChildren(curNode: Node): VisitAction {
        if (let Some(typeConv) <- (curNode as TypeConvExpr)) {
            if (stopIf(walkTypeOption(typeConv.typeNode))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(typeConv.expr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkSpawnExprChildren(curNode: Node): VisitAction {
        if (let Some(spawnExpr) <- (curNode as SpawnExpr)) {
            if (stopIf(walkExprOption(spawnExpr.arg))) { return VisitAction.STOP_NOW }
            if (stopIf(walkExprOption(spawnExpr.task))) { return VisitAction.STOP_NOW }
            if (let Some(futureObj) <- spawnExpr.futureObj) {
                if (stopIf(WalkNode(futureObj))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkSynchronizedExprChildren(curNode: Node): VisitAction {
        if (let Some(sync) <- (curNode as SynchronizedExpr)) {
            if (stopIf(walkExprOption(sync.mutex))) { return VisitAction.STOP_NOW }
            if (!walkExprDesugar || sync.desugarExpr.isNone()) {
                if (let Some(body) <- sync.body) {
                    if (stopIf(WalkNode(body))) { return VisitAction.STOP_NOW }
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkRefTypeChildren(curNode: Node): VisitAction {
        if (let Some(refType) <- (curNode as RefType)) {
            if (stopIf(walkOptionalList(refType.GetTypeArgumentsOrNone()))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkParenTypeChildren(curNode: Node): VisitAction {
        if (let Some(parenType) <- (curNode as ParenType)) {
            if (stopIf(walkTypeOption(parenType.innerType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkQualifiedTypeChildren(curNode: Node): VisitAction {
        if (let Some(qualified) <- (curNode as QualifiedType)) {
            if (stopIf(walkTypeOption(qualified.baseType))) { return VisitAction.STOP_NOW }
            if (stopIf(walkOptionalList(qualified.GetTypeArgumentsOrNone()))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkOptionTypeChildren(curNode: Node): VisitAction {
        if (let Some(optionType) <- (curNode as OptionType)) {
            if (let Some(desugarType) <- optionType.desugarType) {
                if (stopIf(WalkNode(desugarType))) { return VisitAction.STOP_NOW }
            }
            if (stopIf(walkTypeOption(optionType.componentType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkConstantTypeChildren(curNode: Node): VisitAction {
        if (let Some(constantType) <- (curNode as ConstantType)) {
            if (stopIf(walkExprOption(constantType.constantExpr))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkVarrayTypeChildren(curNode: Node): VisitAction {
        if (let Some(varrayType) <- (curNode as VArrayType)) {
            if (stopIf(walkTypeOption(varrayType.typeArgument))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(varrayType.constantType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkFuncTypeChildren(curNode: Node): VisitAction {
        if (let Some(funcType) <- (curNode as FuncType)) {
            let wkXs56 = funcType.paramTypes
            let wkN56 = wkXs56.size
            var wkI56 = 0
            while (wkHasNext(wkXs56, wkN56, wkI56)) {
                let ty = wkXs56[wkI56]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI56 += 1
            }
            if (stopIf(walkTypeOption(funcType.retType))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTupleTypeChildren(curNode: Node): VisitAction {
        if (let Some(tupleType) <- (curNode as TupleType)) {
            let wkXs57 = tupleType.fieldTypes
            let wkN57 = wkXs57.size
            var wkI57 = 0
            while (wkHasNext(wkXs57, wkN57, wkI57)) {
                let ty = wkXs57[wkI57]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI57 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkGenericChildren(curNode: Node): VisitAction {
        if (let Some(generic) <- (curNode as Generic)) {
            let wkXs58 = generic.typeParameters
            let wkN58 = wkXs58.size
            var wkI58 = 0
            while (wkHasNext(wkXs58, wkN58, wkI58)) {
                let param = wkXs58[wkI58]
                if (stopIf(WalkNode(param))) { return VisitAction.STOP_NOW }
                wkI58 += 1
            }
            let wkXs59 = generic.genericConstraints
            let wkN59 = wkXs59.size
            var wkI59 = 0
            while (wkHasNext(wkXs59, wkN59, wkI59)) {
                let constraint = wkXs59[wkI59]
                if (stopIf(WalkNode(constraint))) { return VisitAction.STOP_NOW }
                wkI59 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkGenericConstraintChildren(curNode: Node): VisitAction {
        if (let Some(constraint) <- (curNode as GenericConstraint)) {
            if (let Some(refType) <- constraint.refType) {
                if (stopIf(WalkNode(refType))) { return VisitAction.STOP_NOW }
            }
            let wkXs60 = constraint.upperBounds
            let wkN60 = wkXs60.size
            var wkI60 = 0
            while (wkHasNext(wkXs60, wkN60, wkI60)) {
                let upperBound = wkXs60[wkI60]
                if (stopIf(WalkNode(upperBound))) { return VisitAction.STOP_NOW }
                wkI60 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkConstPatternChildren(curNode: Node): VisitAction {
        if (let Some(constPattern) <- (curNode as ConstPattern)) {
            if (stopIf(walkExprOption(constPattern.literal))) { return VisitAction.STOP_NOW }
            if (let Some(callExpr) <- constPattern.operatorCallExpr) {
                if (stopIf(WalkNode(callExpr))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkVarPatternChildren(curNode: Node): VisitAction {
        if (let Some(varPattern) <- (curNode as VarPattern)) {
            if (let Some(decl) <- varPattern.varDecl) {
                if (stopIf(WalkNode(decl))) { return VisitAction.STOP_NOW }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTuplePatternChildren(curNode: Node): VisitAction {
        if (let Some(tuplePattern) <- (curNode as TuplePattern)) {
            let wkXs61 = tuplePattern.patterns
            let wkN61 = wkXs61.size
            var wkI61 = 0
            while (wkHasNext(wkXs61, wkN61, wkI61)) {
                let patternValue = wkXs61[wkI61]
                if (stopIf(WalkNode(patternValue))) { return VisitAction.STOP_NOW }
                wkI61 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkTypePatternChildren(curNode: Node): VisitAction {
        if (let Some(typePattern) <- (curNode as TypePattern)) {
            if (stopIf(walkPatternOption(typePattern.pattern))) { return VisitAction.STOP_NOW }
            if (stopIf(walkTypeOption(typePattern.typeNode))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkEnumPatternChildren(curNode: Node): VisitAction {
        if (let Some(enumPattern) <- (curNode as EnumPattern)) {
            if (stopIf(walkExprOption(enumPattern.constructor))) { return VisitAction.STOP_NOW }
            let wkXs62 = enumPattern.patterns
            let wkN62 = wkXs62.size
            var wkI62 = 0
            while (wkHasNext(wkXs62, wkN62, wkI62)) {
                let patternValue = wkXs62[wkI62]
                if (stopIf(WalkNode(patternValue))) { return VisitAction.STOP_NOW }
                wkI62 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkVarOrEnumPatternChildren(curNode: Node): VisitAction {
        if (let Some(varOrEnum) <- (curNode as VarOrEnumPattern)) {
            if (stopIf(walkPatternOption(varOrEnum.pattern))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkExceptTypePatternChildren(curNode: Node): VisitAction {
        if (let Some(exceptPattern) <- (curNode as ExceptTypePattern)) {
            if (stopIf(walkPatternOption(exceptPattern.pattern))) { return VisitAction.STOP_NOW }
            let wkXs63 = exceptPattern.types
            let wkN63 = wkXs63.size
            var wkI63 = 0
            while (wkHasNext(wkXs63, wkN63, wkI63)) {
                let ty = wkXs63[wkI63]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI63 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkCommandTypePatternChildren(curNode: Node): VisitAction {
        if (let Some(commandPattern) <- (curNode as CommandTypePattern)) {
            if (stopIf(walkPatternOption(commandPattern.pattern))) { return VisitAction.STOP_NOW }
            let wkXs64 = commandPattern.types
            let wkN64 = wkXs64.size
            var wkI64 = 0
            while (wkHasNext(wkXs64, wkN64, wkI64)) {
                let ty = wkXs64[wkI64]
                if (stopIf(WalkNode(ty))) { return VisitAction.STOP_NOW }
                wkI64 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkAnnotationChildren(curNode: Node): VisitAction {
        if (let Some(annotation) <- (curNode as Annotation)) {
            if (stopIf(walkExprOption(annotation.baseExpr))) { return VisitAction.STOP_NOW }
            let wkXs65 = annotation.args
            let wkN65 = wkXs65.size
            var wkI65 = 0
            while (wkHasNext(wkXs65, wkN65, wkI65)) {
                let arg = wkXs65[wkI65]
                if (stopIf(WalkNode(arg))) { return VisitAction.STOP_NOW }
                wkI65 += 1
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMacroExpandExprChildren(curNode: Node): VisitAction {
        if (let Some(macroExpr) <- (curNode as MacroExpandExpr)) {
            if (stopIf(walkMacroInvocation(macroExpr.invocation))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMacroExpandDeclChildren(curNode: Node): VisitAction {
        if (let Some(macroDecl) <- (curNode as MacroExpandDecl)) {
            if (stopIf(walkMacroInvocation(macroDecl.invocation))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func walkMacroExpandParamChildren(curNode: Node): VisitAction {
        if (let Some(macroParam) <- (curNode as MacroExpandParam)) {
            if (stopIf(walkMacroInvocation(macroParam.invocation))) { return VisitAction.STOP_NOW }
        }
        return VisitAction.WALK_CHILDREN
    }
}

public type ConstWalker = Walker
