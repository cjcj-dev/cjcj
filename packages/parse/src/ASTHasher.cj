package cjcj::parse

import cjcj::utils.{CJC_ASSERT, FileUtil}
import std.collection.*
import std.sort.*
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

private var g_packagePath: Option<String> = None
private let g_trimPaths: ArrayList<String> = ArrayList<String>()

public func TrimPackagePath(path: String): String {
    if (!g_trimPaths.isEmpty()) {
        return FileUtil.RemovePathPrefix(path, g_trimPaths.toArray())
    }
    if (let Some(packagePath) <- g_packagePath) {
        if (path.startsWith(packagePath)) {
            if (path.size > packagePath.size && (path[packagePath.size] == b'/' || path[packagePath.size] == b'\\') &&
                !(packagePath[packagePath.size - 1] == b'/' || packagePath[packagePath.size - 1] == b'\\')) {
                return path[packagePath.size + 1..]
            }
            return path[packagePath.size..]
        }
    }
    return path
}

public func GetTrimmedPath(file: Option<File>): String {
    let source = file ?? return ""
    var path = source.filePath
    if (let Some(pkg) <- source.curPackage) {
        @When[os == "Windows"]
        let pkgName = pkg.fullPackageName + "\\"
        @When[os != "Windows"]
        let pkgName = pkg.fullPackageName + "/"
        if (path.startsWith(pkgName)) {
            path = path[pkgName.size..]
        }
    }
    return TrimPackagePath(path)
}

public class ASTHasher {
    private let srcInfo: (Bool, Bool)
    private let needLineInfo: Bool

    public init(srcInfo!: (Bool, Bool) = (false, false)) {
        this.srcInfo = srcInfo
        needLineInfo = srcInfo[0] || srcInfo[1]
    }

    public static func InitTrimPaths(op: GlobalOptions): Unit {
        g_packagePath = op.packagePaths.get(0)
        g_trimPaths.clear()
        for (path in op.removedPathPrefix) {
            g_trimPaths.add(path)
        }
    }

    @OverflowWrapping
    public static func CombineHash(acc: UInt64, value: UInt64): UInt64 {
        return acc ^ (value + 0x9e3779b9u64 + (acc << 6) + (acc >> 2))
    }

    public static func HashDeclBody(decl: Option<Decl>): UInt64 {
        let value = decl ?? return 0u64
        let hasher = ASTHasherImpl()
        hasher.HashDeclBody(value)
        hasher.value
    }

    public static func HashDeclSignature(decl: Option<Decl>): UInt64 {
        SigHash(decl ?? return 0u64)
    }

    public static func HashSpecs(pk: Package): UInt64 {
        let a = ASTHasherImpl()
        return a.HashSpecs(pk)
    }

    public static func HashSpecs(file: File): UInt64 {
        let a = ASTHasherImpl()
        for (importSpec in file.imports) {
            if (!importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
                a.Hash(importSpec, mode: NON_POSITION)
            }
        }
        if (let Some(pkgSpec) <- file.packageSpec) {
            a.Hash(pkgSpec, mode: NON_POSITION)
        }
        return a.value
    }

    public static func SigHash(decl: Decl): UInt64 {
        let a = ASTHasherImpl()
        a.HashSpecificModifiers(decl, [TokenKind.PUBLIC, TokenKind.PROTECTED, TokenKind.PRIVATE, TokenKind.INTERNAL])
        if (!IsClassOrEnumConstructor(decl) && decl.astKind != ASTKind.EXTEND_DECL) {
            if (let Some(generic) <- decl.GetGeneric()) {
                a.SuperHash(generic.typeParameters, mode: NON_POSITION)
                a.HashConstraints(generic)
            }
        }
        if (let Some(typeAlias) <- (decl as TypeAliasDecl)) {
            a.HashTypeAlias(typeAlias)
        }
        if (let Some(typeDecl) <- (decl as InheritableDecl)) {
            if (typeDecl.astKind != ASTKind.EXTEND_DECL) {
                for (parent in SortParentTypes(typeDecl)) {
                    let _ = a.Hash(parent, mode: NON_POSITION)
                }
            }
        }
        return a.value
    }

    public static func SrcUseHash(decl: Decl): UInt64 {
        let a = ASTHasherImpl()
        a.HashSpecificModifiers(decl, [
            TokenKind.OPEN, TokenKind.ABSTRACT, TokenKind.SEALED, TokenKind.MUT, TokenKind.STATIC, TokenKind.CONST,
            TokenKind.FOREIGN, TokenKind.DEMODE, TokenKind.EXCLAVE
        ])
        a.SrcUseHashAnnotations(decl.annotations)
        if (let Some(varDecl) <- (decl as VarDecl) &&
            (decl.astKind == ASTKind.VAR_DECL || decl.astKind == ASTKind.FUNC_PARAM)) {
            a.CombineHash(varDecl.isVar)
            a.CombineHash(varDecl.isConst)
        }
        if (let Some(propDeclValue) <- (decl as PropDecl)) {
            a.SuperHash(propDeclValue.typeNode, mode: NON_POSITION)
        }
        return a.value
    }

    public static func HashMemberAPIs(memberAPIs: ArrayList<Decl>, forExport!: Bool = false): UInt64 {
        let hasher = ASTHasherImpl()
        let sortedMembers = memberAPIs.clone()
        sort(sortedMembers, by: { left: Decl, right: Decl =>
            left.rawMangleName.compare(right.rawMangleName)
        }, stable: true)
        for (memberAPI in sortedMembers) {
            hasher.HashMemberSignature(memberAPI, forExport: forExport)
            hasher.HashSpecificModifiers(memberAPI, [
                TokenKind.PUBLIC, TokenKind.PROTECTED, TokenKind.PRIVATE, TokenKind.INTERNAL, TokenKind.MUT,
                TokenKind.STATIC, TokenKind.DEMODE, TokenKind.EXCLAVE
            ])
        }
        return hasher.value
    }

    public static func ExportedSignatureHash(decl: Decl, sourceSig: UInt64): UInt64 {
        if (let Some(fd) <- (decl as FuncDecl)) {
            let hasher = ASTHasherImpl()
            hasher.value = sourceSig
            hasher.HashFunctionInterface(fd)
            return hasher.value
        }
        if (let Some(typeDecl) <- (decl as InheritableDecl)) {
            let members = GetVisibleAPIs(typeDecl.GetMemberDeclPtrs())
            return CombineHash(sourceSig, HashMemberAPIs(members, forExport: true))
        }
        return sourceSig
    }

    public static func BodyHash(decl: Decl, srcInfo!: (Bool, Bool) = (false, false),
        hashAnnos!: Bool = true): UInt64 {
        return ASTHasher(srcInfo: srcInfo).HashBody(decl, hashAnnos: hashAnnos)
    }

    public func HashBody(decl: Decl, hashAnnos!: Bool = true): UInt64 {
        let a = ASTHasherImpl(needLineInfo: needLineInfo)
        a.HashSpecificModifiers(decl, [TokenKind.OVERRIDE, TokenKind.REDEF, TokenKind.UNSAFE])
        if (hashAnnos) {
            a.BodyHashAnnotations(decl.annotations)
        }
        let mode = if (needLineInfo) { ALL } else { NON_POSITION }
        if (decl.astKind == ASTKind.GLOBAL_ASM_DECL) {
            return a.Hash(decl, mode: mode)
        }

        if (let Some(outer) <- decl.outerDecl) {
            if (outer.astKind == ASTKind.ENUM_DECL && decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                return a.value
            }
        }

        if (let Some(varDecl) <- (decl as VarDeclAbstract)) {
            if (varDecl.astKind == ASTKind.PROP_DECL) {
                return a.value
            }
            if (let Some(initExprValue) <- varDecl.initializer) {
                let _ = a.Hash(initExprValue, mode: mode)
            }
            if (let Some(outer) <- varDecl.outerDecl) {
                if (outer.astKind == ASTKind.STRUCT_DECL || outer.astKind == ASTKind.CLASS_DECL) {
                    return a.value
                }
            }
            if (needLineInfo) {
                a.CombineHash(decl.begin)
            }
        }
        if (let Some(funcBody) <- GetFuncBody(decl)) {
            a.HashBodyOfFuncLike(funcBody, srcInfo)
        }

        if (let Some(classDecl) <- (decl as ClassDecl)) {
            for (member in classDecl.GetMemberDeclPtrs()) {
                if (let Some(memberFunc) <- (member as FuncDecl)) {
                    if (memberFunc.IsFinalizer()) {
                        a.HashMemberSignature(memberFunc)
                    }
                }
            }
        }

        if (let Some(extendDecl) <- (decl as ExtendDecl) && extendDecl.inheritedTypes.isEmpty()) {
            return a.value
        }

        if (let Some(typeDecl) <- (decl as InheritableDecl)) {
            let visibleAPIs = GetVisibleAPIs(typeDecl.GetMemberDeclPtrs())
            sort(visibleAPIs, by: { left: Decl, right: Decl =>
                left.rawMangleName.compare(right.rawMangleName)
            }, stable: true)
            for (visibleAPI in visibleAPIs) {
                a.HashMemberSignature(visibleAPI)
                a.HashSpecificModifiers(visibleAPI, [
                    TokenKind.PUBLIC, TokenKind.PROTECTED, TokenKind.INTERNAL, TokenKind.PRIVATE, TokenKind.MUT,
                    TokenKind.STATIC, TokenKind.DEMODE, TokenKind.EXCLAVE
                ])
            }
        }
        return a.value
    }

    public static func ImportedDeclBodyHash(decl: Decl): UInt64 {
        if (let Some(fd) <- (decl as FuncDecl)) {
            let body = fd.funcBody ?? return 0u64
            var hash = if (body.body.isSome()) { HashImportedBody(fd) } else { 0u64 }
            // A default argument can be exported even when the containing function is signature-only.
            for (list in body.paramLists) {
                for (param in list.params) {
                    if (let Some(defaultFunc) <- param.desugarDecl &&
                        (let Some(defaultBody) <- defaultFunc.funcBody) && defaultBody.body.isSome()) {
                        hash = CombineHash(hash, HashImportedBody(defaultFunc))
                    }
                }
            }
            return hash
        }
        if (!decl.IsConst() && (let Some(vd) <- (decl as VarDecl)) && vd.initializer.isNone()) {
            return 0u64
        }
        return HashImportedBody(decl)
    }

    private static func HashImportedBody(decl: Decl): UInt64 {
        let originalBodyHash = decl.GetHashOrNone()?.bodyHash ?? 0u64
        let a = ASTHasherImpl()
        let newBodyHash = ASTHasher.BodyHash(decl, srcInfo: (false, false))
        let _ = a.CombineTwoHashes(originalBodyHash)
        let _ = a.CombineTwoHashes(newBodyHash)
        return a.value
    }

    public static func VirtualHash(decl: Decl, forExport!: Bool = false): UInt64 {
        CJC_ASSERT(forExport || decl.astKind != ASTKind.INTERFACE_DECL)
        let virtuals = ArrayList<Decl>()
        for (member in decl.GetMemberDeclPtrs()) {
            if (IsVirtual(member)) {
                virtuals.add(member)
            }
        }
        let a = ASTHasherImpl()
        for (member in virtuals) {
            a.HashMemberSignature(member, forExport: forExport)
        }
        return a.value
    }
}

@When[test]
@Test
func interleavedBodyHashesKeepTheirLineInfo(): Unit {
    let decl = VarDecl()
    let literal = LitConstExpr()
    literal.curFile = Some(File())
    decl.initializer = literal
    literal.begin = Position(1, 2, 3)
    let plain = ASTHasher.BodyHash(decl)
    for (info in [(true, false), (false, true)]) {
        literal.begin = Position(1, 2, 3)
        let withLines = ASTHasher.BodyHash(decl, srcInfo: info)
        let debug = ASTHasher(srcInfo: info)
        let release = ASTHasher()
        @Expect(debug.HashBody(decl), withLines)
        @Expect(release.HashBody(decl), plain)
        literal.begin = Position(1, 9, 3)
        @Expect(debug.HashBody(decl) != withLines)
        @Expect(release.HashBody(decl), plain)
    }
}

private func SortParentTypes(decl: InheritableDecl): ArrayList<Type> {
    let parents = ArrayList<Type>()
    let beginIndex: Int64 = if (decl.astKind == ASTKind.CLASS_DECL) { 1 } else { 0 }
    for (index in beginIndex..decl.inheritedTypes.size) {
        parents.add(decl.inheritedTypes[index])
    }
    sort(parents, by: { left: Type, right: Type =>
        left.ToString().compare(right.ToString())
    }, stable: true)
    if (decl.astKind == ASTKind.CLASS_DECL && !decl.inheritedTypes.isEmpty()) {
        parents.add(decl.inheritedTypes[0])
    }
    return parents
}

private func IsVisibleAPI(member: Decl): Bool {
    return member.TestAttr(Attribute.PUBLIC) ||
        (member.outerDecl.getOrThrow().astKind != ASTKind.EXTEND_DECL && member.TestAttr(Attribute.PROTECTED))
}

private func GetVisibleAPIs(allMembers: ArrayList<Decl>): ArrayList<Decl> {
    let ret = ArrayList<Decl>()
    for (member in allMembers) {
        if (let Some(memberFunc) <- (member as FuncDecl)) {
            if (memberFunc.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT, Attribute.CONSTRUCTOR) ||
                memberFunc.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR)) {
                continue
            }
            if (memberFunc.IsFinalizer()) {
                continue
            }
            if (IsVisibleAPI(memberFunc)) {
                ret.add(memberFunc)
            }
        }
        if (let Some(memberProp) <- (member as PropDecl)) {
            if (memberProp.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)) {
                continue
            }
            if (IsVisibleAPI(memberProp)) {
                ret.add(memberProp)
            }
        }
    }
    return ret
}

private func GetFuncBody(decl: Decl): Option<FuncBody> {
    match (decl) {
        case funcDecl: FuncDecl => funcDecl.funcBody
        case ctor: PrimaryCtorDecl => ctor.funcBody
        case mainDecl: MainDecl => mainDecl.funcBody
        case macroDecl: MacroDecl => macroDecl.funcBody
        case _ => None
    }
}

private func IsVirtual(decl: Decl): Bool {
    if (decl.TestAttr(Attribute.IMPORTED)) {
        return decl.TestAttr(Attribute.OPEN) || decl.TestAttr(Attribute.ABSTRACT)
    }
    let outer = decl.outerDecl ?? return false
    if (outer.astKind != ASTKind.CLASS_DECL && outer.astKind != ASTKind.INTERFACE_DECL) {
        return false
    }
    if (outer.astKind == ASTKind.INTERFACE_DECL && !decl.TestAttr(Attribute.STATIC)) {
        return true
    }
    if (decl.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
        return false
    }
    if (outer.TestAttr(Attribute.ABSTRACT) && !decl.TestAttr(Attribute.STATIC)) {
        if (let Some(funcDeclValue) <- (decl as FuncDecl)) {
            if (let None <- funcDeclValue.funcBody.getOrThrow().body) {
                return true
            }
        }
        if (let Some(propDeclValue) <- (decl as PropDecl)) {
            if (propDeclValue.getters.isEmpty() && propDeclValue.setters.isEmpty()) {
                return true
            }
        }
    }
    return decl.TestAttr(Attribute.OPEN) || decl.TestAttr(Attribute.ABSTRACT)
}

private func IsClassOrEnumConstructor(decl: Decl): Bool {
    return decl.TestAttr(Attribute.CONSTRUCTOR) || decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)
}
