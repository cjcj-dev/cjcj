package cjcj::mangle

import std.collection.*
import std.env.getVariable
import cjcj::ast.*
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, TaskQueue, TaskResult}

private func MangleTypeMode(mode: ASTMode): String {
    return match (mode) {
        case ASTMode.NOT => ""
        case ASTMode.FULL => "QLE"
        case ASTMode.HALF => "QlE"
    }
}

private func GetParentDecl(decl: FuncDecl): Option<Decl> {
    if (let Some(body) <- decl.funcBody) {
        if (let Some(parent) <- body.parentClassLike) {
            return parent
        }
        if (let Some(parent) <- body.parentStruct) {
            return parent
        }
        if (let Some(parent) <- body.parentEnum) {
            return parent
        }
    }
    return decl.outerDecl
}

private func unsupportedTy(kind: TypeKind, context: String): String {
    throw IllegalArgumentException(context + ": " + TypeKindName(kind))
}

private func isMangledToExportForTestBefore(decl: Decl, prefix: ArrayList<Node>): Bool {
    if (decl.TestAttr(Attribute.FOR_TEST)) {
        return true
    }
    for (node in prefix) {
        if (node.TestAttr(Attribute.FOR_TEST)) {
            return true
        }
    }
    return false
}

private func fnv1aHash(str: String): UInt64 {
    var hash: UInt64 = 2166136261u64
    for (ch in str.toArray()) {
        hash = ((hash ^ UInt64(ch)) * 16777619u64) & 0xffffffffu64
    }
    return hash
}

private func toBase62(value: UInt64): String {
    let base62Chars = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    var current = value
    var result = ""
    while (current > 0u64) {
        let idx = Int64(current % UInt64(base62Chars.size))
        result += base62Chars[idx..idx + 1]
        current /= UInt64(base62Chars.size)
    }
    let length: Int64 = 13
    while (result.size < length) {
        result += "0"
    }
    var reversed = ""
    var idx = result.size - 1
    while (idx >= 0) {
        reversed += result[idx..idx + 1]
        idx--
    }
    return if (reversed.size > length) { reversed[0..length] } else { reversed }
}

// A component owns every exportId it writes, including recursively emitted members.
// References read by generic-parameter IDs join the same component as their writer.
private class ExportIdWork {
    public let entries = ArrayList<(Int64, Decl)>()
    public var failedIndex: Int64 = -1
    public var error: Option<Exception> = None

    public init() {}
}

public open class BaseMangler {
    public var moduleDelimiter: String = MANGLE_DOLLAR_PREFIX
    public var lambdaCounter: Int64 = 0
    public var exportIdMode: Bool = false
    // BaseMangler.h:184 unordered_map<string, Ptr<ManglerContext>>. HashMap so clear drops values
    // (ConcurrentHashMap.remove keeps removed values reachable).
    public let manglerCtxTable: HashMap<String, ManglerContext>
    private var pendingContexts: Option<HashMap<String, ArrayList<Package>>> = None
    private let activeSubst: Option<TypeSubst>
    private let localFuncOrdinal: (FuncDecl) -> Int64
    private let instanceFile: Option<File>
    private let instanceExtendIndex: Option<Int64>

    public init() {
        this(MANGLE_DOLLAR_PREFIX)
    }

    public init(delimiter: String) {
        moduleDelimiter = delimiter
        manglerCtxTable = HashMap<String, ManglerContext>()
        localFuncOrdinal = { _ => 0 }
        activeSubst = None
        instanceFile = None
        instanceExtendIndex = None
    }

    protected init(base: BaseMangler, subst: TypeSubst, file: Option<File>, extendIndex: Option<Int64>,
        localFuncOrdinal!: (FuncDecl) -> Int64 = { _ => 0 }) {
        moduleDelimiter = base.moduleDelimiter
        manglerCtxTable = base.manglerCtxTable
        pendingContexts = base.pendingContexts
        exportIdMode = base.exportIdMode
        this.localFuncOrdinal = localFuncOrdinal
        activeSubst = subst
        instanceFile = file
        instanceExtendIndex = extendIndex
    }

    // A call-local view shares lookup tables but never writes the generic declaration
    // or publishes substitution state into a mangler used by another worker.
    public func MangleDeclWithSubst(decl: Decl, subst: TypeSubst, file!: Option<File> = None,
        extendIndex!: Option<Int64> = None, localFuncOrdinal!: (FuncDecl) -> Int64 = { _ => 0 }): String {
        return SubstitutingMangler(this, subst, file, extendIndex, localFuncOrdinal).Mangle(decl)
    }

    public func ClearManglerCtxTable(): Unit {
        pendingContexts = None
        manglerCtxTable.clear()
    }

    public func MangleWithDeclPrefix(decl: Decl, prefix: ArrayList<Decl>): String {
        let nodePrefix = ArrayList<Node>()
        for (node in prefix) {
            nodePrefix.add(node)
        }
        return Mangle(decl, nodePrefix)
    }

    public func Mangle(decl: Decl): String {
        let prefix = ArrayList<Node>()
        var outerDecl = decl.outerDecl
        while (let Some(outer) <- outerDecl) {
            prefix.add(outer)
            outerDecl = outer.outerDecl
        }
        reverseDecls(prefix)
        return Mangle(decl, prefix)
    }

    public func Mangle(decl: Decl, prefix: ArrayList<Node>): String {
        if (decl.TestAttr(Attribute.NO_MANGLE)) {
            return decl.identifier.Val()
        }
        let genericsTypeStack = ArrayList<String>()
        if (decl.astKind == ASTKind.VAR_DECL) {
            return CJMangledCompression(MangleVarDecl((decl as VarDecl).getOrThrow(), prefix))
        }
        if (decl.astKind == ASTKind.FUNC_DECL) {
            return CJMangledCompression(MangleFunctionDecl((decl as FuncDecl).getOrThrow(), prefix, genericsTypeStack, true))
        }
        if (decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
            return CJMangledCompression(MangleVarWithPatternDecl((decl as VarWithPatternDecl).getOrThrow(), prefix))
        }
        return CJMangledCompression(DeclName(decl, prefix, genericsTypeStack, true))
    }

    public func MangleFunctionDecl(funcDecl: FuncDecl, prefix: ArrayList<Node>,
        genericsTypeStack: ArrayList<String>, _: Bool): String {
        if (activeSubst.isNone() && !funcDecl.mangledName.isEmpty()) {
            return funcDecl.mangledName
        }
        if ((funcDecl.TestAttr(Attribute.GENERIC_INSTANTIATED) ||
            (activeSubst.isSome() && funcDecl.TestAttr(Attribute.GENERIC))) && prefix.isEmpty()) {
            let newPrefix = ArrayList<Node>()
            var outerDecl = funcDecl.outerDecl
            while (let Some(outer) <- outerDecl) {
                newPrefix.add(outer)
                outerDecl = outer.outerDecl
            }
            reverseDecls(newPrefix)
            var mangled = DeclName(funcDecl, newPrefix, genericsTypeStack, true, withSuffix: false)
            mangled += MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleReceiverMode(funcDecl)
            mangled += MangleFuncParams(funcDecl, genericsTypeStack, false)
            return mangled
        }
        if (let None <- funcDecl.outerDecl) {
            if (let Some(special) <- GetSpecialFuncName(funcDecl)) {
                return special
            }
        }
        if (let Some(entryName) <- MangleEntryFunction(funcDecl)) {
            return entryName
        }
        var mangled = ""
        if (funcDecl.TestAttr(Attribute.HAS_INITIAL)) {
            CJC_NULLPTR_CHECK(funcDecl.ownerFunc)
            let owner = funcDecl.ownerFunc.getOrThrow()
            let newPrefix = ArrayList<Node>()
            newPrefix.add(owner)
            var outerDecl = owner.outerDecl
            while (let Some(outer) <- outerDecl) {
                newPrefix.add(outer)
                outerDecl = outer.outerDecl
            }
            reverseDecls(newPrefix)
            let mangledPrefix = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
            let ownerMangled = DeclName(funcDecl, newPrefix, genericsTypeStack, true, withSuffix: true)
            mangled += MANGLE_CANGJIE_PREFIX + MANGLE_FUNC_PARA_INIT_PREFIX +
                ownerMangled[mangledPrefix.size..ownerMangled.size - 1]
            mangled += MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleReceiverMode(funcDecl)
        } else {
            mangled = DeclName(funcDecl, prefix, genericsTypeStack, true, withSuffix: false)
            mangled += MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleReceiverMode(funcDecl)
        }
        mangled += MangleFuncParams(funcDecl, genericsTypeStack, false)
        return mangled
    }

    public func DeclName(decl: Decl, prefix: ArrayList<Node>, genericsTypeStack: ArrayList<String>,
        declare: Bool, withSuffix!: Bool = true): String {
        if (activeSubst.isNone() && !decl.mangledName.isEmpty() && isMangledToExportForTestBefore(decl, prefix)) {
            return decl.mangledName
        }
        var newMangled = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
        if (decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
            newMangled += ManglePackage(decl)
            newMangled += MangleVarWithPatternDecl((decl as VarWithPatternDecl).getOrThrow(), prefix)
        } else if (decl.astKind == ASTKind.EXTEND_DECL) {
            newMangled += ManglePrefix(decl, prefix, genericsTypeStack, declare)
            newMangled += MangleExtendEntity((decl as ExtendDecl).getOrThrow(), genericsTypeStack, declare)
            newMangled += MangleGenericArguments(decl, genericsTypeStack, declare)
        } else {
            newMangled += ManglePrefix(decl, prefix, genericsTypeStack, declare)
            let useInternalIdent = decl.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.MAIN_ENTRY) &&
                decl.astKind != ASTKind.PRIMARY_CTOR_DECL
            if (useInternalIdent) {
                let staticPrefix = if (decl.TestAttr(Attribute.STATIC) && decl.identifier.Val() != STATIC_INIT_FUNC) {
                    "static."
                } else {
                    ""
                }
                newMangled += MangleName(MANGLE_LT_PREFIX + staticPrefix + decl.identifier.Val() + MANGLE_GT_PREFIX)
            } else if (decl.TestAttr(Attribute.OPERATOR) && OperatorTypeMangle(decl.identifier.Val()).isSome()) {
                newMangled += OperatorTypeMangle(decl.identifier.Val()).getOrThrow()
            } else if (decl.identifier.Val().startsWith(MANGLE_DOLLAR_PREFIX) &&
                (EndsWith(decl.identifier.Val(), SPECIAL_NAME_FOR_SET) || EndsWith(decl.identifier.Val(), SPECIAL_NAME_FOR_GET))) {
                newMangled += MangleName(decl.identifier.Val()[MANGLE_CHAR_LEN..decl.identifier.Val().size - MANGLE_PROP_LEN])
                newMangled += if (EndsWith(decl.identifier.Val(), SPECIAL_NAME_FOR_SET)) { "ps" } else { "pg" }
            } else {
                var name = decl.identifier.Val()
                if (decl.astKind == ASTKind.GENERIC_PARAM_DECL) {
                    if (let Some(outer) <- decl.outerDecl) {
                        if (outer.TestAnyAttr(Attribute.COMMON, Attribute.SPECIFIC) &&
                            outer.TestAttr(Attribute.GENERIC)) {
                            if (let Some(genericsTy) <- decl.GetTy()) {
                                var found = false
                                var reverseIndex: Int64 = genericsTypeStack.size - 1
                                while (reverseIndex >= 0) {
                                    if (genericsTypeStack[reverseIndex] == genericsTy.name) {
                                        name = MANGLE_GENERIC_TYPE_PREFIX + DecimalToManglingNumber("${reverseIndex}")
                                        found = true
                                        break
                                    }
                                    reverseIndex--
                                }
                                if (!found) {
                                    throw IllegalArgumentException("Using undeclared generic type: " + genericsTy.name)
                                }
                            }
                        }
                    }
                } else if (decl.TestAttr(Attribute.HAS_INITIAL)) {
                    if (let Some(pos) <- decl.identifier.Val().indexOf(MANGLE_DOT_PREFIX)) {
                        name = decl.identifier.Val()[0..pos]
                    }
                }
                newMangled += MangleName(name)
                if (decl.IsFunc() && IsLocalFunc((decl as FuncDecl).getOrThrow())) {
                    newMangled += GetMangledLocalFuncIndex((decl as FuncDecl).getOrThrow())
                }
            }
            newMangled += MangleGenericArguments(decl, genericsTypeStack, declare)
        }
        if (withSuffix) {
            newMangled += MANGLE_SUFFIX
        }
        return newMangled
    }

    public func ManglePrefix(node: Node, prefix: ArrayList<Node>, genericsTypeStack: ArrayList<String>,
        declare: Bool): String {
        let mangled = StringBuilder()
        var outerMostNode: Option<Node> = None
        var prefixIndex: Int64 = 0
        for (curPrefix in prefix) {
            if (curPrefix.astKind == ASTKind.CLASS_DECL || curPrefix.astKind == ASTKind.INTERFACE_DECL ||
                curPrefix.astKind == ASTKind.ENUM_DECL || curPrefix.astKind == ASTKind.STRUCT_DECL ||
                curPrefix.astKind == ASTKind.BUILTIN_DECL) {
                mangled.append(MangleName((curPrefix as Decl).getOrThrow().identifier.Val()))
                let genericArgs = MangleGenericArgumentsHelper((curPrefix as Decl).getOrThrow(), genericsTypeStack, true)
                if (!genericArgs.isEmpty()) {
                    mangled.append(genericArgs + MANGLE_SUFFIX)
                }
            } else if (curPrefix.astKind == ASTKind.VAR_DECL) {
                if (curPrefix.TestAttr(Attribute.GLOBAL)) {
                    mangled.append(MangleName((curPrefix as Decl).getOrThrow().identifier.Val()))
                }
            } else if (curPrefix.astKind == ASTKind.FUNC_DECL) {
                mangled.append(MangleName((curPrefix as Decl).getOrThrow().identifier.Val()))
                if (IsLocalFunc((curPrefix as FuncDecl).getOrThrow())) {
                    mangled.append(GetMangledLocalFuncIndex((curPrefix as FuncDecl).getOrThrow()))
                }
                mangled.append(MangleGenericArgumentsHelper((curPrefix as Decl).getOrThrow(), genericsTypeStack, true) +
                    MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleFuncParams((curPrefix as FuncDecl).getOrThrow(), genericsTypeStack, false) +
                    MANGLE_SUFFIX)
            } else if (curPrefix.astKind == ASTKind.EXTEND_DECL) {
                let isInitFunc = node.astKind == ASTKind.FUNC_DECL && node.TestAttr(Attribute.HAS_INITIAL)
                let useExtendEntity = node.astKind == ASTKind.GENERIC_PARAM_DECL ||
                    (node.TestAttr(Attribute.PRIVATE) && !isInitFunc) ||
                    (isInitFunc && (node as FuncDecl).getOrThrow().ownerFunc.getOrThrow().TestAttr(Attribute.PRIVATE))
                if (useExtendEntity) {
                    mangled.append(MangleExtendEntity((curPrefix as ExtendDecl).getOrThrow(), genericsTypeStack, declare))
                } else if (let Some(extendedType) <- (curPrefix as ExtendDecl).getOrThrow().extendedType) {
                    if (let Some(ty) <- extendedType.GetTy()) {
                        mangled.append(MANGLE_EXTEND_PREFIX + MangleSemaType(ty, genericsTypeStack, declare: true))
                    }
                }
            } else if (curPrefix.astKind == ASTKind.LAMBDA_EXPR) {
                let outerNode = if (let Some(value) <- FindOuterNodeOfLambda(prefix, prefixIndex)) {
                    value
                } else {
                    throw IllegalArgumentException("Outer container of lambda is not found.")
                }
                var pkgName = ""
                if (ASTKindIndex(outerNode.astKind) >= ASTKindIndex(ASTKind.DECL) &&
                    ASTKindIndex(outerNode.astKind) <= ASTKindIndex(ASTKind.INVALID_DECL)) {
                    pkgName = (outerNode as Decl).getOrThrow().fullPackageName
                } else {
                    for (lambdaPrefixDecl in prefix) {
                        if (ASTKindIndex(lambdaPrefixDecl.astKind) >= ASTKindIndex(ASTKind.DECL) &&
                            ASTKindIndex(lambdaPrefixDecl.astKind) <= ASTKindIndex(ASTKind.INVALID_DECL)) {
                            pkgName = (lambdaPrefixDecl as Decl).getOrThrow().fullPackageName
                            break
                        }
                    }
                }
                pkgName = ManglerContext.ReduceUnitTestPackageName(pkgName)
                if (pkgName.isEmpty()) {
                    throw IllegalArgumentException("Package name of lambda is empty.")
                }
                let ctx = if (let Some(value) <- LookupContext(pkgName)) {
                    value
                } else {
                    throw IllegalArgumentException("Mangler context not prepared for package: " + pkgName)
                }
                let lambdaIndex = if (let Some(value) <- ctx.GetIndexOfLambda(outerNode, (curPrefix as LambdaExpr).getOrThrow())) {
                    value
                } else {
                    throw IllegalArgumentException("Index of lambda is not found.")
                }
                mangled.append(MANGLE_LAMBDA_PREFIX + DecimalToManglingNumber("${lambdaIndex}"))
            } else if (curPrefix.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                if (curPrefix.TestAttr(Attribute.GLOBAL)) {
                    var mangleStr = ""
                    var patternContainsVar = false
                    let varDeclCollection = HashSet<Decl>()
                    let vwpDecl = (curPrefix as VarWithPatternDecl).getOrThrow()

                    func patternWalkThrough(pattern: Pattern): Unit {
                        if (!mangleStr.isEmpty()) {
                            return
                        }
                        if (pattern.astKind == ASTKind.VAR_PATTERN) {
                            let varDecl = (pattern as VarPattern).getOrThrow().varDecl.getOrThrow()
                            mangleStr = MangleName(varDecl.identifier.Val())
                            if (varDeclCollection.contains(varDecl)) {
                                patternContainsVar = true
                            }
                        }

                        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
                            for (item in (pattern as TuplePattern).getOrThrow().patterns) {
                                patternWalkThrough(item)
                            }
                        } else if (pattern.astKind == ASTKind.ENUM_PATTERN) {
                            for (item in (pattern as EnumPattern).getOrThrow().patterns) {
                                patternWalkThrough(item)
                            }
                        }
                    }

                    func collectAllVarPattern(pattern: Pattern): Unit {
                        if (pattern.astKind == ASTKind.VAR_PATTERN) {
                            let varDecl = (pattern as VarPattern).getOrThrow().varDecl.getOrThrow()
                            varDeclCollection.add(varDecl)
                            return
                        }
                        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
                            for (item in (pattern as TuplePattern).getOrThrow().patterns) {
                                collectAllVarPattern(item)
                            }
                        } else if (pattern.astKind == ASTKind.ENUM_PATTERN) {
                            for (item in (pattern as EnumPattern).getOrThrow().patterns) {
                                collectAllVarPattern(item)
                            }
                        }
                    }

                    if (let Some(pattern) <- vwpDecl.irrefutablePattern) {
                        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
                            for (item in (pattern as TuplePattern).getOrThrow().patterns) {
                                collectAllVarPattern(item)
                            }
                        } else if (pattern.astKind == ASTKind.ENUM_PATTERN) {
                            for (item in (pattern as EnumPattern).getOrThrow().patterns) {
                                collectAllVarPattern(item)
                            }
                        }

                        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
                            for (item in (pattern as TuplePattern).getOrThrow().patterns) {
                                patternWalkThrough(item)
                                if (!mangleStr.isEmpty()) {
                                    break
                                }
                            }
                        } else if (pattern.astKind == ASTKind.ENUM_PATTERN) {
                            for (item in (pattern as EnumPattern).getOrThrow().patterns) {
                                patternWalkThrough(item)
                                if (!mangleStr.isEmpty()) {
                                    break
                                }
                            }
                        }
                    }

                    if (patternContainsVar) {
                    } else if (!mangleStr.isEmpty()) {
                        mangled.append(mangleStr)
                    } else {
                        let index = GetIndexOfWildcard(vwpDecl, prefix)
                        mangleStr += MANGLE_ANONYMOUS_VARIABLE_PREFIX
                        mangleStr += DecimalToManglingNumber("${index}")
                        mangled.append(mangleStr)
                    }
                }
            }
            if (let None <- outerMostNode) {
                outerMostNode = curPrefix
            }
            prefixIndex++
        }
        var result = mangled.toString()
        let outer = outerMostNode ?? node
        if (outer.TestAttr(Attribute.PRIVATE)) {
            let file = if (let Some(file) <- instanceFile) { file } else if (let Some(value) <- outer.curFile) {
                value
            } else {
                throw IllegalArgumentException("Private prefix node has no current file.")
            }
            let fileName = file.fileName
            result = MANGLE_FILE_ID_PREFIX + if (BaseMangler.IsHashable(fileName)) {
                BaseMangler.HashToBase62(fileName)
            } else {
                BaseMangler.FileNameWithoutExtension(fileName) + MANGLE_DOLLAR_PREFIX
            } + result
        }
        if (node.astKind == ASTKind.LAMBDA_EXPR) {
            var reverseIndex = prefix.size - 1
            while (reverseIndex >= 0) {
                let packagePrefixDecl = prefix[reverseIndex]
                if (ASTKindIndex(packagePrefixDecl.astKind) >= ASTKindIndex(ASTKind.DECL) &&
                    ASTKindIndex(packagePrefixDecl.astKind) <= ASTKindIndex(ASTKind.INVALID_DECL)) {
                    result = ManglePackage((packagePrefixDecl as Decl).getOrThrow()) + result
                    break
                }
                reverseIndex--
            }
        } else {
            result = ManglePackage((node as Decl).getOrThrow()) + result
        }
        return result
    }

    public func ManglePackage(decl: Decl): String {
        let genericPackageName = ManglePackageNameForGeneric(decl)
        return if (genericPackageName.isEmpty()) { MangleFullPackageName(decl) } else { genericPackageName }
    }

    public func MangleFullPackageName(packageName: String): String {
        var orgName = ""
        var newPkgName = packageName
        if (let Some(pos) <- packageName.indexOf("::")) {
            orgName = packageName[0..pos + 1]
            if (packageName.size > pos + 2) {
                newPkgName = packageName[pos + 2..]
            } else {
                newPkgName = ""
            }
        }
        if (let Some(shortName) <- StdPackageMangle(newPkgName)) {
            return shortName
        }
        return MangleName(orgName + newPkgName)
    }

    public func MangleFullPackageName(decl: Decl): String {
        return MangleFullPackageName(decl.fullPackageName)
    }

    public func GetPrefixOfType(ty: Ty): String {
        return match (ty.kind) {
            case TypeKind.TYPE_ENUM => MANGLE_TYPE_ENUM_PREFIX
            case TypeKind.TYPE_INTERFACE => MANGLE_TYPE_CLASS_PREFIX
            case TypeKind.TYPE_CLASS => MANGLE_TYPE_CLASS_PREFIX
            case TypeKind.TYPE_STRUCT => MANGLE_TYPE_STRUCT_PREFIX
            case _ => unsupportedTy(ty.kind, "Unexpected user-defined type")
        }
    }

    public func MangleSemaType(ty: Ty): String {
        let genericsTypeStack = ArrayList<String>()
        return MangleSemaType(ty, genericsTypeStack, declare: true)
    }

    public func MangleSemaType(ty: Ty, genericsTypeStack: ArrayList<String>, declare!: Bool = false,
        isCollectGTy!: Bool = true): String {
        if (let Some(primitive) <- PrimitiveTypeMangle(ty.kind)) {
            return primitive
        }
        if (ty.kind == TypeKind.TYPE_GENERICS) {
            if ((let Some(subst) <- activeSubst) && (let Some(param) <- (ty as GenericsTy)) &&
                (let Some(concrete) <- subst.Get(param))) {
                return MangleSemaType(concrete, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy)
            }
            if (declare || isCollectGTy) {
                return MangleGenericType(ty, genericsTypeStack, declare: declare)
            }
            return MangleGenericType(ty)
        }
        if (ty.kind == TypeKind.TYPE_POINTER) {
            return MangleCPointerType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_ENUM) {
            return MangleEnumType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_ARRAY) {
            return MangleRawArrayType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_VARRAY) {
            return MangleVArrayType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_TUPLE) {
            return MangleTupleType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_FUNC) {
            return MangleFuncType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_STRUCT || ty.kind == TypeKind.TYPE_INTERFACE ||
            ty.kind == TypeKind.TYPE_CLASS) {
            return MangleUserDefinedType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
        }
        if (ty.kind == TypeKind.TYPE_CSTRING) {
            return MangleCStringType()
        }
        return ""
    }

    public func MangleUserDefinedType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        if (ty.kind != TypeKind.TYPE_ENUM && ty.kind != TypeKind.TYPE_STRUCT &&
            ty.kind != TypeKind.TYPE_CLASS && ty.kind != TypeKind.TYPE_INTERFACE) {
            return unsupportedTy(ty.kind, "Unexpected user-defined type")
        }
        let decl = if (let Some(value) <- Ty.GetDeclOfTy(ty)) {
            value
        } else {
            return unsupportedTy(ty.kind, "User-defined type has no declaration")
        }
        if (IsAutoBoxedBaseDecl(decl)) {
            return decl.mangledName
        }
        let mangledName = StringBuilder()
        mangledName.append(GetPrefixOfType(ty))
        mangledName.append(MANGLE_NESTED_PREFIX)
        let genericPkgName = ManglePackageNameForGeneric(decl)
        if (!genericPkgName.isEmpty()) {
            mangledName.append(genericPkgName)
        } else {
            mangledName.append(MangleFullPackageName(decl))
        }
        if (decl.TestAttr(Attribute.PRIVATE) && decl.linkage == Linkage.INTERNAL) {
            if (let Some(file) <- decl.curFile) {
                mangledName.append(MANGLE_FILE_ID_PREFIX + fileIdFor(file))
            } else {
                throw IllegalArgumentException("Private internal type declaration has no current file.")
            }
        }
        mangledName.append(MangleName(decl.identifier.Val()))
        if (let Some(_) <- decl.GetGeneric()) {
            mangledName.append(MANGLE_GENERIC_PREFIX)
        }
        for (arg in ty.typeArgs) {
            mangledName.append(MangleSemaType(arg, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy))
        }
        mangledName.append(MANGLE_SUFFIX)
        return mangledName.toString()
    }

    public func MangleGenericArguments(decl: Decl, genericsTypeStack: ArrayList<String>, declare: Bool): String {
        return MangleGenericArgumentsHelper(decl, genericsTypeStack, declare, isCollectGTy: false)
    }

    public func MangleGenericArgumentsHelper(decl: Decl, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        let args = ArrayList<Ty>()
        if (decl.GetTy().isSome() && !decl.GetTy().getOrThrow().IsFunc()) {
            for (arg in decl.GetTy().getOrThrow().typeArgs) { args.add(arg) }
        } else if (decl.astKind == ASTKind.FUNC_DECL) {
            let body = (decl as FuncDecl).getOrThrow().funcBody.getOrThrow()
            if (let Some(generic) <- body.generic) {
                for (arg in generic.typeParameters) { args.add(arg.GetTy().getOrThrow()) }
            }
        }
        if (args.isEmpty()) {
            return ""
        }
        let mangled = StringBuilder()
        mangled.append(MANGLE_GENERIC_PREFIX)
        for (arg in args) {
            mangled.append(MangleSemaType(arg, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy))
        }
        return mangled.toString()
    }

    public open func MangleEntryFunction(funcDecl: FuncDecl): Option<String> {
        if (funcDecl.identifier.Val() == MAIN_INVOKE && funcDecl.TestAttr(Attribute.GLOBAL)) {
            return USER_MAIN_MANGLED_NAME
        }
        if (funcDecl.identifier.Val() == TEST_ENTRY_NAME) {
            return TEST_ENTRY_NAME
        }
        return None
    }

    public func MangleEnumType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        return MangleUserDefinedType(ty, genericsTypeStack, declare, isCollectGTy: isCollectGTy)
    }

    public func MangleRawArrayType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        if (ty.typeArgs.isEmpty()) {
            return unsupportedTy(ty.kind, "RawArray type has no element type")
        }
        var dims = (ty as ArrayTy).getOrThrow().dims
        var elem = ty.typeArgs[0]
        if (let Some(subst) <- activeSubst) {
            let seen = HashSet<Int64>()
            while (true) {
                if (!seen.add(elem.objectId)) {
                    throw IllegalArgumentException("Cyclic RawArray element substitution")
                }
                if ((let Some(param) <- (elem as GenericsTy)) && (let Some(value) <- subst.Get(param))) {
                    elem = value
                } else if ((let Some(inner) <- (elem as ArrayTy)) && !inner.typeArgs.isEmpty()) {
                    dims += inner.dims
                    elem = inner.typeArgs[0]
                } else {
                    break
                }
            }
        }
        return MANGLE_TYPE_ARRAY_PREFIX + DecimalToManglingNumber("${dims}") +
            MangleSemaType(elem, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy)
    }

    public func MangleVArrayType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        let mangled = StringBuilder()
        mangled.append(MANGLE_VARRAY_PREFIX + DecimalToManglingNumber("${(ty as VArrayTy).getOrThrow().size}"))
        for (arg in ty.typeArgs) {
            mangled.append(MangleSemaType(arg, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy))
        }
        return mangled.toString()
    }

    public func MangleTupleType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        let mangled = StringBuilder()
        mangled.append(MANGLE_TUPLE_PREFIX + DecimalToManglingNumber("${ty.typeArgs.size}"))
        for (arg in ty.typeArgs) {
            mangled.append(MangleSemaType(arg, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy))
        }
        mangled.append(MANGLE_SUFFIX)
        return mangled.toString()
    }

    public func MangleFuncType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        let funcTy = (ty as FuncTy).getOrThrow()
        let mangled = StringBuilder()
        mangled.append(if (funcTy.IsCFunc()) { MANGLE_CFUNC_PREFIX } else { MANGLE_GENERAL_FUNC_PREFIX })
        var retTy = MangleSemaType(funcTy.retTy, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy)
        if (retTy.isEmpty()) { retTy = MANGLE_VOID_TY_SUFFIX }
        mangled.append(retTy)
        mangled.append(MangleTypeMode(funcTy.retMode))
        for (i in 0..funcTy.paramTys.size) {
            mangled.append(MangleSemaType(funcTy.paramTys[i], genericsTypeStack, declare: declare,
                isCollectGTy: isCollectGTy))
            mangled.append(MangleTypeMode(funcTy.ParamMode(i)))
        }
        mangled.append(MANGLE_SUFFIX)
        return mangled.toString()
    }

    private func MangleReceiverMode(fd: FuncDecl): String {
        return match (GetReceiverMode(fd)) {
            case ASTMode.NOT => ""
            case ASTMode.FULL => "WLE"
            case ASTMode.HALF => "WlE"
        }
    }

    public func MangleFuncParams(funcDecl: FuncDecl, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        if (let Some(body) <- funcDecl.funcBody) {
            if (body.paramLists.isEmpty() || body.paramLists[0].params.isEmpty()) {
                return MANGLE_VOID_TY_SUFFIX
            }
            var mangled = ""
            let sig = funcDecl.GetTy().flatMap({ ty => ty as FuncTy })
            let params = body.paramLists[0].params
            for (i in 0..params.size) {
                let param = params[i]
                if (let Some(ty) <- param.GetTy()) {
                    if (ty.kind != TypeKind.TYPE_INITIAL) {
                        mangled += MangleSemaType(ty, genericsTypeStack, declare: declare, isCollectGTy: isCollectGTy)
                        if ((let Some(ft) <- sig) && ft.paramTys.size == params.size) {
                            mangled += MangleTypeMode(ft.ParamMode(i))
                        }
                    }
                } else {
                    throw IllegalArgumentException("Function parameter has no semantic type: " + param.identifier.Val())
                }
            }
            return mangled
        }
        return MANGLE_VOID_TY_SUFFIX
    }

    public func MangleCPointerType(ty: Ty, genericsTypeStack: ArrayList<String>, declare: Bool,
        isCollectGTy!: Bool = true): String {
        if (ty.typeArgs.isEmpty()) {
            return unsupportedTy(ty.kind, "CPointer type has no element type")
        }
        return MANGLE_POINTER_PREFIX + MangleSemaType(ty.typeArgs[0], genericsTypeStack, declare: declare,
            isCollectGTy: isCollectGTy)
    }

    public func MangleGenericType(ty: Ty): String {
        return MANGLE_GENERIC_TYPE_PREFIX + MangleName(ty.name)
    }

    public func MangleGenericType(ty: Ty, genericsTypeStack: ArrayList<String>, declare!: Bool = false): String {
        var index: Int64 = 0
        if (declare) {
            index = genericsTypeStack.size
            genericsTypeStack.add(ty.name)
        } else {
            var found = false
            var reverseIndex: Int64 = genericsTypeStack.size - 1
            while (reverseIndex >= 0) {
                if (genericsTypeStack[reverseIndex] == ty.name) {
                    index = reverseIndex
                    found = true
                    break
                }
                reverseIndex--
            }
            if (!found) {
                throw IllegalArgumentException("Using undeclared generic type: " + ty.name)
            }
        }
        return MANGLE_GENERIC_TYPE_PREFIX + DecimalToManglingNumber("${index}")
    }

    public func MangleCStringType(): String {
        return "k"
    }

    public func MangleVarDecl(decl: VarDecl, prefix: ArrayList<Node>): String {
        var mangleStr = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
        let genericsTypeStack = ArrayList<String>()
        mangleStr += ManglePrefix(decl, prefix, genericsTypeStack, false)
        mangleStr += MangleName(decl.identifier.Val())
        if (IsLocalVariable(decl)) {
            if (let Some(ctx) <- LookupContext(decl.fullPackageName)) {
                mangleStr += MANGLE_COUNT_PREFIX
                if (let Some(outerNode) <- findOuterNodeOfLocal(prefix)) {
                    if (outerNode.astKind == ASTKind.CLASS_DECL || outerNode.astKind == ASTKind.INTERFACE_DECL ||
                        outerNode.astKind == ASTKind.STRUCT_DECL) {
                        mangleStr += DecimalToManglingNumber("0")
                    } else {
                        let indexOption = ctx.GetIndexOfVar(outerNode, decl)
                        CJC_ASSERT(indexOption.isSome())
                        let index = indexOption.getOrThrow()
                        mangleStr += DecimalToManglingNumber("${index}")
                    }
                }
            }
        }
        mangleStr += MANGLE_SUFFIX
        return mangleStr
    }

    public func GetIndexOfWildcard(vwpDecl: VarWithPatternDecl, prefix: ArrayList<Node>): Int64 {
        let pattern = if (let Some(value) <- vwpDecl.irrefutablePattern) {
            value
        } else {
            throw IllegalArgumentException("VarWithPattern declaration has no irrefutable pattern.")
        }
        if (!ManglerContext.CheckAllElementsWildcard(pattern)) {
            throw IllegalArgumentException("VarWithPattern declaration is not an all-wildcard pattern.")
        }
        let pkgName = ManglerContext.ReduceUnitTestPackageName(vwpDecl.fullPackageName)
        if (pkgName.isEmpty()) {
            throw IllegalArgumentException("Package name of VarWithPattern declaration is empty.")
        }
        let ctx = if (let Some(value) <- LookupContext(pkgName)) {
            value
        } else {
            throw IllegalArgumentException("Mangler context not prepared for package: " + pkgName)
        }
        if (vwpDecl.TestAttr(Attribute.GLOBAL)) {
            let file = if (let Some(value) <- vwpDecl.curFile) {
                value
            } else {
                throw IllegalArgumentException("Global VarWithPattern declaration has no current file.")
            }
            if (let Some(index) <- ctx.GetIndexOfGlobalWildcardVar(file, vwpDecl)) {
                return index
            }
        } else if (let Some(outerNode) <- findOuterNodeOfLocal(prefix)) {
            if (let Some(index) <- ctx.GetIndexOfLocalWildcardVar(outerNode, vwpDecl)) {
                return index
            }
        } else {
            throw IllegalArgumentException("Outer scope of local VarWithPattern declaration is not found.")
        }
        throw IllegalArgumentException("Index of VarWithPattern declaration is not found.")
    }

    public func MangleVarWithPatternDecl(vwpDecl: VarWithPatternDecl, prefix: ArrayList<Node>): String {
        if (let Some(pattern) <- vwpDecl.irrefutablePattern) {
            if (let Some(varDecl) <- firstVarPatternDecl(pattern)) {
                return MangleVarDecl(varDecl, prefix)
            }
        }
        let index = GetIndexOfWildcard(vwpDecl, prefix)
        var mangleStr = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
        let genericsTypeStack = ArrayList<String>()
        mangleStr += ManglePrefix(vwpDecl, prefix, genericsTypeStack, true)
        if (vwpDecl.TestAttr(Attribute.GLOBAL)) {
            let file = if (let Some(value) <- vwpDecl.curFile) {
                value
            } else {
                throw IllegalArgumentException("Global VarWithPattern declaration has no current file.")
            }
            mangleStr += MANGLE_FILE_ID_PREFIX + fileIdFor(file)
        }
        mangleStr += MANGLE_ANONYMOUS_VARIABLE_PREFIX
        mangleStr += DecimalToManglingNumber("${index}")
        mangleStr += MANGLE_SUFFIX
        return mangleStr
    }

    public func MangleExtendEntity(extendDecl: ExtendDecl, genericsTypeStack: ArrayList<String>, declare: Bool): String {
        let extNode = if (let Some(value) <- extendDecl.extendedType) {
            value
        } else {
            throw IllegalArgumentException("Extend declaration has no extended type.")
        }
        let extTy = if (let Some(value) <- extNode.GetTy()) {
            value
        } else {
            throw IllegalArgumentException("Extend declaration extended type has no semantic type.")
        }
        let targetFile = if (let Some(file) <- instanceFile) { file } else if (let Some(value) <- extendDecl.curFile) {
            value
        } else {
            throw IllegalArgumentException("Extend declaration has no current file.")
        }
        let extendIndex = instanceExtendIndex ?? LookupExtendIndex(extendDecl, targetFile)
        var mangled = MANGLE_EXTEND_PREFIX + MangleSemaType(extTy, genericsTypeStack, declare: declare)
        mangled += MANGLE_FILE_ID_PREFIX + fileIdFor(targetFile)
        mangled += MANGLE_COUNT_PREFIX + DecimalToManglingNumber("${extendIndex}")
        return mangled
    }

    private func LookupExtendIndex(decl: ExtendDecl, file: File): Int64 {
        let ctx = LookupContext(ManglerContext.ReduceUnitTestPackageName(decl.fullPackageName)) ??
            throw IllegalArgumentException("Mangler context not prepared for package: " + decl.fullPackageName)
        return ctx.GetIndexOfExtend(file, decl) ??
            throw IllegalArgumentException("Extend declaration not registered in mangler context.")
    }

    public func MangleLambda(lambda: LambdaExpr, prefix: ArrayList<Node>): String {
        let outerNode = if (let Some(value) <- FindOuterNodeOfLambda(prefix, prefix.size)) {
            value
        } else {
            throw IllegalArgumentException("Outer container of lambda is not found.")
        }
        var pkgName = ""
        if (let Some(decl) <- (outerNode as Decl)) {
            pkgName = decl.fullPackageName
        } else {
            for (node in prefix) {
                if (let Some(decl) <- (node as Decl)) {
                    pkgName = decl.fullPackageName
                    break
                }
            }
        }
        pkgName = ManglerContext.ReduceUnitTestPackageName(pkgName)
        if (pkgName.isEmpty()) {
            throw IllegalArgumentException("Package name of lambda is empty.")
        }
        let ctx = if (let Some(value) <- LookupContext(pkgName)) {
            value
        } else {
            throw IllegalArgumentException("Mangler context not prepared for package: " + pkgName)
        }
        let index = if (let Some(value) <- ctx.GetIndexOfLambda(outerNode, lambda)) {
            value
        } else {
            throw IllegalArgumentException("Index of lambda is not found.")
        }
        var mangleStr = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
        let genericsTypeStack = ArrayList<String>()
        mangleStr += ManglePrefix(lambda, prefix, genericsTypeStack, true)
        mangleStr += MANGLE_LAMBDA_PREFIX + DecimalToManglingNumber("${index}") + MANGLE_SUFFIX
        return CJMangledCompression(mangleStr)
    }

    public func GetMangledLocalFuncIndex(decl: FuncDecl): String {
        if (let Some(outerNode) <- GetOuterDecl(decl)) {
            let pkgName = ManglerContext.ReduceUnitTestPackageName(decl.fullPackageName)
            let ctx = if (let Some(value) <- LookupContext(pkgName)) {
                value
            } else {
                throw IllegalArgumentException("Mangler context not prepared for package: " + pkgName)
            }
            let index = if (activeSubst.isSome() && decl.TestAttr(Attribute.GENERIC)) {
                ctx.CountFuncs(outerNode, decl.identifier.Val()) + localFuncOrdinal(decl)
            } else if (let Some(value) <- ctx.GetIndexOfFunc(outerNode, decl)) {
                value
            } else {
                throw IllegalArgumentException("Index of local function is not found: " + decl.identifier.Val())
            }
            if (index > 0) {
                return MANGLE_COUNT_PREFIX + DecimalToManglingNumber("${index - 1}")
            }
        } else {
            if (IsLocalFunc((decl as FuncDecl).getOrThrow())) {
                throw IllegalArgumentException("Outer declaration of local function is not found: " + decl.identifier.Val())
            }
        }
        return ""
    }

    public func IsLocalVariable(decl: Decl): Bool {
        if (decl.astKind != ASTKind.VAR_DECL) {
            return false
        }
        let isStaticMemberVar = if (let Some(outer) <- decl.outerDecl) {
            (outer.IsClassLikeDecl() || outer.IsStructOrClassDecl()) && decl.TestAttr(Attribute.STATIC)
        } else {
            false
        }
        return !decl.TestAttr(Attribute.GLOBAL) && !isStaticMemberVar
    }

    public func IsLocalFunc(funcDecl: FuncDecl): Bool {
        if (let Some(outer) <- funcDecl.outerDecl) {
            return !funcDecl.TestAttr(Attribute.GLOBAL) && !outer.IsNominalDecl()
        }
        return false
    }

    public func GetAnyMangledTypeName(): String {
        return "CNat3AnyE"
    }

    // A serial specialization walk only needs scope ordinals for packages whose
    // declarations actually occur in a mangled name. Its substitution views
    // share both the pending groups and the materialized contexts.
    public func DeferContexts(groups: HashMap<String, ArrayList<Package>>): Unit {
        pendingContexts = groups
    }

    public func LookupContext(name: String): Option<ManglerContext> {
        if (let Some(ctx) <- manglerCtxTable.get(name)) { return ctx }
        let group = pendingContexts.flatMap({ groups => groups.get(name) }) ?? return None
        let ctx = PrepareContextForPackage(group[0], localVisits: true)
        for (pkg in group) { CollectLocalDecls(ctx, pkg) }
        return ctx
    }

    public func PrepareContextForPackage(pkg: Package, localVisits!: Bool = false): ManglerContext {
        let pkgName = ManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName)
        let ctx = ManglerContext(localVisits: localVisits)
        manglerCtxTable[pkgName] = ctx
        return ctx
    }

    public func CollectLocalDecls(ctx: ManglerContext, pkg: Package): Unit {
        ctx.CollectLocalDecls(pkg)
    }

    public func MangleExportIds(pkg: Package, threadNum!: Int64 = 1,
        prepared!: Option<HashMap<Decl, String>> = None): Unit {
        let ctx = PrepareContextForPackage(pkg)
        let roots = ArrayList<Decl>()
        ctx.CollectLocalDecls(pkg, visitExportRoot: { decl => roots.add(decl) })
        if (threadNum > 1 && roots.size > 1) { ctx.Freeze() }
        exportIdMode = true
        RunExportIdWork(roots, threadNum, prepared, None)
    }

    // Preparation runs before the rest of the frontend is done with the package.
    // Check both global roots and the members/accessors/generic parameters they write.
    public func RefreshExportIds(pkg: Package, prepared: HashMap<Decl, String>, threadNum!: Int64 = 1): Unit {
        // A package name can contribute to IDs of other declarations, such as functions using this type.
        for ((decl, oldPackageName) in prepared) {
            if (oldPackageName != decl.fullPackageName) {
                MangleExportIds(pkg, threadNum: threadNum)
                return
            }
        }
        let roots = ArrayList<Decl>()
        let currentOrdinals = ManglerContext()
        let instantiatedExtends = ArrayList<ExtendDecl>()
        Walker(pkg, localVisits: true, visitPre: { node: Node =>
            if (let Some(ext) <- (node as ExtendDecl)) {
                currentOrdinals.CollectExtend(ext, instantiatedExtends)
            }
            if ((let Some(decl) <- (node as Decl)) && decl.TestAttr(Attribute.GLOBAL)) {
                if (let Some(pattern) <- (decl as VarWithPatternDecl)) {
                    currentOrdinals.SaveGlobalWildcardVar(pattern.curFile.getOrThrow(), pattern)
                }
                if (Ty.IsTyCorrect(decl.GetTy())) { roots.add(decl) }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        for (ext in instantiatedExtends) { currentOrdinals.SaveExtend2CurFile(ext.curFile.getOrThrow(), ext) }

        let previousOrdinals = manglerCtxTable.get(ManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName))
        let dirtyRoots = ArrayList<Decl>()
        let dirty = HashSet<Decl>()
        let touches = HashSet<Decl>()
        let seen = HashSet<Decl>()
        for (decl in roots) {
            touches.clear()
            seen.clear()
            CollectExportIdTouches(decl, touches, seen)
            // A change to an extend ordinal can also change its members' prefixes.
            let prefixChanged = ExportOrdinalChanged(decl, previousOrdinals, currentOrdinals)
            var stale = false
            for (target in touches) {
                if (prefixChanged || ExportIdNeedsRefresh(target, prepared)) {
                    dirty.add(target)
                    stale = true
                }
            }
            if (stale) { dirtyRoots.add(decl) }
        }
        if (dirtyRoots.isEmpty()) { return }
        let ctx = PrepareContextForPackage(pkg)
        CollectLocalDecls(ctx, pkg)
        if (threadNum > 1 && dirtyRoots.size > 1) { ctx.Freeze() }
        exportIdMode = true
        RunExportIdWork(dirtyRoots, threadNum, None, Some(dirty))
    }

    private func ExportOrdinalChanged(decl: Decl, previous: Option<ManglerContext>, current: ManglerContext): Bool {
        if (let Some(ext) <- (decl as ExtendDecl)) {
            let file = ext.curFile.getOrThrow()
            return previous.flatMap({ ctx => ctx.FindExtendIndex(file, ext) }) != current.FindExtendIndex(file, ext)
        }
        if (let Some(pattern) <- (decl as VarWithPatternDecl)) {
            let file = pattern.curFile.getOrThrow()
            return previous.flatMap({ ctx => ctx.GetIndexOfGlobalWildcardVar(file, pattern) }) !=
                current.GetIndexOfGlobalWildcardVar(file, pattern)
        }
        return false
    }

    private func ExportIdNeedsRefresh(decl: Decl, prepared: HashMap<Decl, String>): Bool {
        if (decl.astKind == ASTKind.PRIMARY_CTOR_DECL) { return false }
        if (decl.exportId.isEmpty() || !prepared.contains(decl)) { return true }
        // The later mangling stage fills mangledName, which MangleFunctionDecl uses
        // in preference to regenerating a function's name. DeclName does so for test exports.
        if (decl.mangledName.isEmpty() || decl.exportId == decl.mangledName || decl.TestAttr(Attribute.NO_MANGLE)) {
            return false
        }
        return match (decl.astKind) {
            case ASTKind.FUNC_DECL => true
            case ASTKind.VAR_DECL | ASTKind.VAR_WITH_PATTERN_DECL => false
            case _ =>
                var outer: Option<Decl> = decl
                while (let Some(node) <- outer) {
                    if (node.TestAttr(Attribute.FOR_TEST)) { return true }
                    outer = node.outerDecl
                }
                false
        }
    }

    private func RunExportIdWork(roots: ArrayList<Decl>, threadNum: Int64, prepared: Option<HashMap<Decl, String>>,
        dirty: Option<HashSet<Decl>>): Unit {
        if (threadNum <= 1 || roots.size <= 1) {
            if (let Some(snapshot) <- prepared) {
                let seen = HashSet<Decl>()
                let targets = HashSet<Decl>()
                for (decl in roots) { CollectExportIdTouches(decl, targets, seen) }
                for (target in targets) { snapshot[target] = target.fullPackageName }
            }
            for (decl in roots) { decl.exportId = ComputeExportId(decl, dirty) }
            return
        }
        let work = PartitionExportIdWork(roots, prepared)
        let workerCount = if (threadNum < work.size) { threadNum } else { work.size }
        let queue = TaskQueue(workerCount)
        let results = ArrayList<TaskResult<Unit>>(workerCount)
        let trace = (getVariable("CJCJ_BACKEND_CONCURRENCY_TRACE") ?? "") == "1"
        for (stride in 0..workerCount) {
            results.add(queue.AddTask<Unit>({ =>
                // The table itself is worker-local; its contexts are read-only here.
                let worker = BaseMangler(moduleDelimiter)
                worker.exportIdMode = true
                for ((name, context) in manglerCtxTable) { worker.manglerCtxTable[name] = context }
                let id = Thread.currentThread.id
                var groupIndex = stride
                while (groupIndex < work.size) {
                    let group = work[groupIndex]
                    let first = group.entries[0][0]
                    if (trace) { eprintln("export-id-worker begin group=${first} thread=${id}") }
                    try {
                        for ((index, decl) in group.entries) {
                            try { decl.exportId = worker.ComputeExportId(decl, dirty) } catch (e: Exception) {
                                group.failedIndex = index
                                group.error = Some(e)
                                break
                            }
                        }
                    } finally {
                        if (trace) { eprintln("export-id-worker end group=${first} thread=${id}") }
                    }
                    groupIndex += workerCount
                }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        var unexpected: Option<Exception> = None
        for (result in results) {
            try { result.get() } catch (e: Exception) {
                if (unexpected.isNone()) { unexpected = Some(e) }
            }
        }
        // A component may contain nonadjacent source roots. Select the earliest failing
        // root, not the first component, after every worker has stopped touching the AST.
        var firstIndex = roots.size
        var failure: Option<Exception> = None
        for (group in work) {
            if (group.failedIndex >= 0 && group.failedIndex < firstIndex) {
                firstIndex = group.failedIndex
                failure = group.error
            }
        }
        if (let Some(e) <- failure) { throw e }
        if (let Some(e) <- unexpected) { throw e }
    }

    private func AddGenericExportIdTouches(decl: Decl, touches: HashSet<Decl>): Unit {
        if (let Some(generic) <- decl.GetGeneric()) {
            for (param in generic.typeParameters) {
                touches.add(param)
                if (let Some(outer) <- param.outerDecl) { touches.add(outer) }
            }
        }
    }

    private func CollectExportIdTouches(decl: Decl, touches: HashSet<Decl>, seen: HashSet<Decl>): Unit {
        if (!seen.add(decl)) { return }
        touches.add(decl)
        if (decl.TestAttr(Attribute.NO_MANGLE) || decl.astKind == ASTKind.PRIMARY_CTOR_DECL) { return }
        if (decl.astKind == ASTKind.FUNC_DECL) {
            if (decl.TestAttr(Attribute.DEFAULT)) {
                if (let Some(outer) <- decl.outerDecl) {
                    if (outer.astKind == ASTKind.INTERFACE_DECL) { AddGenericExportIdTouches(decl, touches) }
                }
            }
            return
        }
        if (let Some(propertyDecl) <- (decl as PropDecl)) {
            for (getter in propertyDecl.getters) { touches.add(getter) }
            for (setter in propertyDecl.setters) { touches.add(setter) }
            return
        }
        for (member in decl.GetMemberDeclPtrs()) { CollectExportIdTouches(member, touches, seen) }
        if (decl.astKind == ASTKind.INTERFACE_DECL && decl.TestAttr(Attribute.GENERIC)) {
            AddGenericExportIdTouches(decl, touches)
        }
    }

    private func PartitionExportIdWork(roots: ArrayList<Decl>, prepared: Option<HashMap<Decl, String>>): ArrayList<ExportIdWork> {
        let parents = ArrayList<Int64>()
        for (index in 0..roots.size) { parents.add(index) }
        func rootOf(index: Int64): Int64 {
            var root = index
            while (parents[root] != root) { root = parents[root] }
            var current = index
            while (parents[current] != current) {
                let next = parents[current]
                parents[current] = root
                current = next
            }
            return root
        }
        let owner = HashMap<Decl, Int64>()
        for (index in 0..roots.size) {
            let touches = HashSet<Decl>()
            CollectExportIdTouches(roots[index], touches, HashSet<Decl>())
            for (decl in touches) {
                if (let Some(snapshot) <- prepared) { snapshot[decl] = decl.fullPackageName }
                if (let Some(previous) <- owner.get(decl)) {
                    let left = rootOf(index)
                    let right = rootOf(previous)
                    if (left < right) { parents[right] = left } else { parents[left] = right }
                } else { owner[decl] = index }
            }
        }
        let groups = HashMap<Int64, ExportIdWork>()
        let ordered = ArrayList<ExportIdWork>()
        for (index in 0..roots.size) {
            let root = rootOf(index)
            if (!groups.contains(root)) {
                let group = ExportIdWork()
                groups[root] = group
                ordered.add(group)
            }
            groups[root].entries.add((index, roots[index]))
        }
        return ordered
    }

    public func MangleExportId(decl: Decl): String {
        return ComputeExportId(decl, None)
    }

    private func NeedsExportId(decl: Decl, dirty: Option<HashSet<Decl>>): Bool {
        if (let Some(targets) <- dirty) { return targets.contains(decl) }
        return true
    }

    private func ComputeExportId(decl: Decl, dirty: Option<HashSet<Decl>>): String {
        let writeId = NeedsExportId(decl, dirty)
        if (decl.TestAttr(Attribute.NO_MANGLE)) {
            return if (writeId) { decl.identifier.Val() } else { decl.exportId }
        }
        if (decl.astKind == ASTKind.PRIMARY_CTOR_DECL) {
            return ""
        }
        if (decl.astKind == ASTKind.FUNC_DECL) {
            if (writeId) { decl.exportId = Mangle(decl) }
            if (decl.TestAttr(Attribute.DEFAULT)) {
                if (let Some(outer) <- decl.outerDecl) {
                    if (outer.astKind == ASTKind.INTERFACE_DECL) {
                        MangleExportIdForGenericParamDecl(decl, dirty)
                    }
                }
            }
            return decl.exportId
        }
        if (let Some(propertyDecl) <- (decl as PropDecl)) {
            for (getter in propertyDecl.getters) {
                if (NeedsExportId(getter, dirty)) { getter.exportId = Mangle(getter) }
            }
            for (setter in propertyDecl.setters) {
                if (NeedsExportId(setter, dirty)) { setter.exportId = Mangle(setter) }
            }
            return if (writeId) { Mangle(decl) + MangleTypeMode(PropertyMode(propertyDecl)) } else { decl.exportId }
        }
        if (writeId) { decl.exportId = Mangle(decl) }
        for (member in decl.GetMemberDeclPtrs()) {
            member.exportId = ComputeExportId(member, dirty)
        }
        if (decl.astKind == ASTKind.INTERFACE_DECL && decl.TestAttr(Attribute.GENERIC)) {
            MangleExportIdForGenericParamDecl(decl, dirty)
        }
        return decl.exportId
    }

    public static func HashToBase62(input: String): String {
        return toBase62(fnv1aHash(input))
    }

    public static func IsHashable(str: String): Bool {
        let fileName = BaseMangler.FileNameWithoutExtension(str)
        if (fileName.size > 12) {
            return true
        }
        for (ch in fileName.toArray()) {
            if (!(IsAlpha(ch) || IsDigit(ch) || ch == b'.' || ch == b'_' || ch == b'-')) {
                return true
            }
        }
        return false
    }

    public static func FileNameWithoutExtension(fileName: String): String {
        if (fileName.size > 3 && EndsWith(fileName, ".cj")) {
            return fileName[0..fileName.size - 3]
        }
        return fileName
    }

    private func ManglePackageNameForGeneric(decl: Decl): String {
        var genericPkg = ""
        var genericDecl = decl.genericDecl
        while (let Some(value) <- genericDecl) {
            genericPkg = MangleFullPackageName(value)
            genericDecl = value.genericDecl
        }
        if (!genericPkg.isEmpty()) {
            return genericPkg
        }
        var outer: Option<Decl> = decl
        while (let Some(current) <- outer) {
            if (let Some(generic) <- current.genericDecl) {
                return MangleFullPackageName(generic)
            }
            outer = GetOuterDecl(current)
        }
        return genericPkg
    }

    private func GetOuterDecl(decl: Decl): Option<Decl> {
        if (decl.astKind != ASTKind.FUNC_DECL) {
            return decl.outerDecl
        }
        return GetParentDecl((decl as FuncDecl).getOrThrow())
    }

    private func FindOuterNodeOfLambda(prefix: ArrayList<Node>, stopExclusive: Int64): Option<Node> {
        var idx = stopExclusive - 1
        while (idx >= 0) {
            let prevPrefix = prefix[idx]
            idx--
            let variable = prevPrefix as VarDeclAbstract
            let outerDecl = variable.flatMap({decl => decl.outerDecl})
            if (prevPrefix.astKind == ASTKind.FUNC_DECL || prevPrefix.astKind == ASTKind.PRIMARY_CTOR_DECL ||
                prevPrefix.astKind == ASTKind.LAMBDA_EXPR ||
                variable.map({decl => decl.TestAttr(Attribute.GLOBAL)}).getOrDefault({ => false }) ||
                outerDecl.map({outer => outer.astKind == ASTKind.CLASS_DECL ||
                    outer.astKind == ASTKind.INTERFACE_DECL || outer.astKind == ASTKind.STRUCT_DECL ||
                    outer.astKind == ASTKind.ENUM_DECL}).getOrDefault({ => false })) {
                return prevPrefix
            }
        }
        return None
    }

    private func GetSpecialFuncName(fd: FuncDecl): Option<String> {
        if (fd.fullPackageName != CORE_PACKAGE_NAME) {
            return None
        }
        return match (fd.identifier.Val()) {
            case "throwGlobalOutOfMemoryError" => "rt$ThrowGlobalOutOfMemoryError"
            case "throwStackOverflowError" => "rt$ThrowStackOverflowError"
            case "throwOutOfMemoryError" => "rt$ThrowOutOfMemoryError"
            case "throwImplicitException" => "rt$ThrowImplicitException"
            case "registerReferenceFinalizer" => "rt$RegisterReferenceFinalizer"
            case "runReferenceHandler" => "rt$RunReferenceHandler"
            case "runReferenceFinalizers" => "rt$RunReferenceFinalizers"
            case "throwArithmeticException" => "rt$ThrowArithmeticException"
            case "throwArithmeticExceptionMsg" => "rt$ThrowArithmeticException_msg"
            case "createArithmeticExceptionMsg" => "rt$CreateArithmeticException_msg"
            case "createOverflowExceptionMsg" => "rt$CreateOverflowException_msg"
            case "throwOverflowException" => "rt$ThrowOverflowException"
            case "throwIndexOutOfBoundsException" => "rt$ThrowIndexOutOfBoundsException"
            case "throwNegativeArraySizeException" => "rt$ThrowNegativeArraySizeException"
            case "callToString" => "rt$CallToString"
            case "checkIsError" => "rt$CheckIsError"
            case "throwError" => "rt$ThrowError"
            case "callPrintStackTrace" => "rt$CallPrintStackTrace"
            case "callPrintStackTraceError" => "rt$CallPrintStackTraceError"
            case _ => None
        }
    }

    private func MangleExportIdForGenericParamDecl(decl: Decl, dirty: Option<HashSet<Decl>>): Unit {
        if (let Some(generic) <- decl.GetGeneric()) {
            for (gpd in generic.typeParameters) {
                let outer = if (let Some(value) <- gpd.outerDecl) {
                    value
                } else {
                    throw IllegalArgumentException("Generic parameter has no outer declaration: " + gpd.identifier.Val())
                }
                if (!NeedsExportId(gpd, dirty) && !NeedsExportId(outer, dirty)) { continue }
                let ty = if (let Some(value) <- gpd.GetTy()) {
                    value
                } else {
                    throw IllegalArgumentException("Generic parameter has no semantic type: " + gpd.identifier.Val())
                }
                let genericsTypeStack = ArrayList<String>()
                gpd.exportId = outer.exportId + MANGLE_WILDCARD_PREFIX + gpd.identifier.Val() +
                    MangleSemaType(ty, genericsTypeStack, declare: false, isCollectGTy: false)
            }
        }
    }

    private func findOuterNodeOfLocal(prefix: ArrayList<Node>): Option<Node> {
        var idx = prefix.size - 1
        while (idx >= 0) {
            let curPrefix = prefix[idx]
            if (curPrefix.astKind == ASTKind.FUNC_DECL ||
                curPrefix.astKind == ASTKind.PRIMARY_CTOR_DECL ||
                curPrefix.astKind == ASTKind.LAMBDA_EXPR ||
                curPrefix.astKind == ASTKind.CLASS_DECL ||
                curPrefix.astKind == ASTKind.INTERFACE_DECL ||
                curPrefix.astKind == ASTKind.STRUCT_DECL ||
                ((curPrefix.astKind == ASTKind.VAR_DECL ||
                    curPrefix.astKind == ASTKind.VAR_WITH_PATTERN_DECL) &&
                    curPrefix.TestAttr(Attribute.GLOBAL))) {
                return curPrefix
            }
            idx--
        }
        return None
    }

    private func firstVarPatternDecl(pattern: Pattern): Option<VarDecl> {
        if (let Some(vp) <- (pattern as VarPattern)) { return vp.varDecl }
        if (let Some(tp) <- (pattern as TuplePattern)) {
            for (child in tp.patterns) {
                if (let Some(found) <- firstVarPatternDecl(child)) { return found }
            }
        } else if (let Some(ep) <- (pattern as EnumPattern)) {
            for (child in ep.patterns) {
                if (let Some(found) <- firstVarPatternDecl(child)) { return found }
            }
        }
        return None
    }

    private func fileIdFor(file: File): String {
        return if (BaseMangler.IsHashable(file.fileName)) {
            BaseMangler.HashToBase62(file.fileName)
        } else {
            BaseMangler.FileNameWithoutExtension(file.fileName) + MANGLE_DOLLAR_PREFIX
        }
    }

    private func reverseDecls(values: ArrayList<Node>): Unit {
        var left: Int64 = 0
        var right = values.size - 1
        while (left < right) {
            let tmp = values[left]
            values[left] = values[right]
            values[right] = tmp
            left++
            right--
        }
    }
}

private class SubstitutingMangler <: BaseMangler {
    private let base: BaseMangler

    init(base: BaseMangler, subst: TypeSubst, file: Option<File>, extendIndex: Option<Int64>,
        localFuncOrdinal: (FuncDecl) -> Int64) {
        super(base, subst, file, extendIndex, localFuncOrdinal: localFuncOrdinal)
        this.base = base
    }

    public override func MangleEntryFunction(decl: FuncDecl): Option<String> {
        return base.MangleEntryFunction(decl)
    }
}
