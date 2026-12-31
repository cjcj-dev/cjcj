package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::modules.SemaImportManager
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateType, WithinFile}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK}

// C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.h:37-47,279-283.
public class ASTFactory {
    internal let bridge: InteropLibBridge
    internal let typeManager: TypeManager
    internal let nameGenerator: NameGenerator
    internal let typeMapper: TypeMapper
    internal let importManager: SemaImportManager
    internal let declarationCache: DeclarationCache

    public init(bridge: InteropLibBridge, typeManager: TypeManager, nameGenerator: NameGenerator,
        typeMapper: TypeMapper, importManager: SemaImportManager, declarationCache: DeclarationCache) {
        this.bridge = bridge
        this.typeManager = typeManager
        this.nameGenerator = nameGenerator
        this.typeMapper = typeMapper
        this.importManager = importManager
        this.declarationCache = declarationCache
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:43-48.
    public static func CreateParamLists(params: ArrayList<FuncParam>): ArrayList<FuncParamList> {
        let paramLists = ArrayList<FuncParamList>()
        // C++ ASTFactory.cpp:51 moves OwnedPtr params (Create.h:95). The one-argument overload clones.
        paramLists.add(CreateFuncParamList(params, None))
        return paramLists
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:50-58.
    public static func GetParams(fn: FuncDecl): ArrayList<FuncParam> {
        CJC_NULLPTR_CHECK(fn.funcBody)
        let paramLists = fn.funcBody.getOrThrow().paramLists
        CJC_ASSERT(paramLists.size == 1)
        return paramLists[0].params
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:60-75.
    public static func CreateVar(name: String, ty: Ty, isVar: Bool,
        initializer!: Option<Expr> = None): VarDecl {
        let result = VarDecl()
        result.identifier = SrcIdentifier(name)
        result.SetTy(ty)
        result.isVar = isVar
        result.EnableAttr(Attribute.COMPILER_ADD)
        result.EnableAttr(Attribute.IMPLICIT_ADD)
        result.EnableAttr(Attribute.NO_REFLECT_INFO)
        result.initializer = initializer
        result.toBeCompiled = true
        return result
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:77-89.
    public static func CreateFunc(name: String, funcTy: FuncTy, params: ArrayList<FuncParam>,
        nodes: ArrayList<Node>): FuncDecl {
        let retTy = funcTy.retTy
        let bodyTy = if (nodes.isEmpty()) { retTy } else { nodes[nodes.size - 1].GetTy().getOrThrow() }
        let body = CreateBlock(nodes, bodyTy)
        let funcBody = CreateFuncBody(CreateParamLists(params), CreateType(retTy), body, retTy)
        let funcDecl = CreateFuncDecl(name, funcBody, funcTy)
        funcBody.funcDecl = funcDecl
        return funcDecl
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:91-98.
    public static func CreateParenExpr(expr: Expr): ParenExpr {
        let parenExpr = ParenExpr()
        parenExpr.SetTy(expr.GetTy().getOrThrow())
        parenExpr.expr = expr
        return parenExpr
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2171-2176.
    public func SetDesugarExpr(original: Expr, desugared: Expr): Unit {
        original.desugarExpr = desugared
        original.desugarExpr.getOrThrow().sourceExpr = original
        CopyBasicInfo(original, original.desugarExpr.getOrThrow())
        AddCurFile(original.desugarExpr.getOrThrow(), file: original.curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1567-1585.
    public func PutDeclToClassLikeBody(decl: Decl, target: ClassLikeDecl): Unit {
        match (target) {
            case interfaceDecl: InterfaceDecl => PutDeclToInterfaceBody(decl, interfaceDecl)
            case classDecl: ClassDecl => PutDeclToClassBody(decl, classDecl)
            case _ => CJC_ABORT()
        }

        decl.outerDecl = target
        decl.curFile = target.curFile
        decl.fullPackageName = target.fullPackageName
        decl.EnableAttr(Attribute.IN_CLASSLIKE)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1587-1591.
    public func PutDeclToClassBody(decl: Decl, target: ClassDecl): Unit {
        let end = target.body.getOrThrow().end
        decl.begin = end
        decl.end = end
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1593-1597.
    public func PutDeclToInterfaceBody(decl: Decl, target: InterfaceDecl): Unit {
        let end = target.body.getOrThrow().end
        decl.begin = end
        decl.end = end
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1599-1605.
    public func PutDeclToFile(decl: Decl, target: File): Unit {
        decl.curFile = target
        decl.begin = target.end
        decl.end = target.end
    }
}

extend ASTFactory {
    // Upstream f94a365c; final form a51ced71 ASTFactory.cpp:1879-1955.
    public func CreateGetCachedSelectorAccess(selector: String, curFile: Option<File>): Expr {
        let ty = bridge.GetNativeObjCSelDecl().getOrThrow().typeNode.getOrThrow().GetTy().getOrThrow()
        let cached = declarationCache.cachedSelectorDecls
        if (let Some(decl) <- cached.get(selector)) {
            let ifNull = ArrayList<Node>()
            ifNull.add(CreateAssignExpr(WithinFile<RefExpr>(CreateRefExpr(decl), curFile),
                CreateRegisterNameCall(selector, curFile), TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
            ifNull.add(WithinFile<RefExpr>(CreateRefExpr(decl), curFile))
            let ifNotNull = ArrayList<Node>()
            ifNotNull.add(WithinFile<RefExpr>(CreateRefExpr(decl), curFile))
            return CreateIfExpr(CreateGetObjcEntityOrNullCall(decl, curFile),
                CreateBlock(ifNull, ty), Some(CreateBlock(ifNotNull, ty)), Some(ty))
        } else {
            var name = "objcSelector$"
            for (ch in selector.runes()) {
                if (ch == r'$') { name += "$DOLLAR$" }
                else if (ch == r':') { name += "$$" }
                else { name += ch.toString() }
            }
            let nullExpr = PointerExpr()
            nullExpr.SetTy(ty)
            let decl = CreateVar(name, ty, true, initializer: nullExpr)
            decl.EnableAttr(Attribute.INTERNAL)
            decl.EnableAttr(Attribute.GLOBAL)
            decl.EnableAttr(Attribute.INITIALIZED)
            PutDeclToFile(decl, curFile.getOrThrow())
            cached[selector] = decl
            return CreateGetCachedSelectorAccess(selector, curFile)
        }
    }

    public func CreateGetCachedClassAccess(className: String, curFile: Option<File>): Expr {
        let ty = bridge.GetNativeObjCClassTy().getOrThrow()
        let cached = declarationCache.cachedClassDecls
        if (let Some(decl) <- cached.get(className)) {
            let ifNull = ArrayList<Node>()
            ifNull.add(CreateAssignExpr(WithinFile<RefExpr>(CreateRefExpr(decl), curFile),
                CreateGetClassCall(className, curFile), TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
            ifNull.add(WithinFile<RefExpr>(CreateRefExpr(decl), curFile))
            let ifNotNull = ArrayList<Node>()
            ifNotNull.add(WithinFile<RefExpr>(CreateRefExpr(decl), curFile))
            return CreateIfExpr(CreateGetObjcEntityOrNullCall(decl, curFile),
                CreateBlock(ifNull, ty), Some(CreateBlock(ifNotNull, ty)), Some(ty))
        } else {
            let nullExpr = PointerExpr()
            nullExpr.SetTy(ty)
            let decl = CreateVar("objcClass$" + className, ty, true, initializer: nullExpr)
            decl.EnableAttr(Attribute.INTERNAL)
            decl.EnableAttr(Attribute.GLOBAL)
            decl.EnableAttr(Attribute.INITIALIZED)
            PutDeclToFile(decl, curFile.getOrThrow())
            cached[className] = decl
            return CreateGetCachedClassAccess(className, curFile)
        }
    }

    public func CreateGetCachedClassAccess(ty: ClassLikeTy, curFile: Option<File>): Expr {
        return CreateGetCachedClassAccess(NameGenerator.GetObjCDeclName(Ty.GetDeclOfTy(ty).getOrThrow()), curFile)
    }
}
