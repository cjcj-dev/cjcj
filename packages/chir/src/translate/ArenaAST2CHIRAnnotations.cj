package cjcj::chir.translate

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import std.collection.*
import cjcj::ast.Annotation as AstAnnotation
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.Expr as AstExpr
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, CJC_ASSERT}

extend ArenaAST2CHIR {
    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:950-967.
    private func CreateAnnotationTargetVar(decl: AstClassDecl, expr: AstExpr, index: Int64): GlobalId {
        let varMangledName = decl.mangledName + ANNOTATION_VAR_POSTFIX + index.toString()
        let loc = TranslateLocationWithoutScope(types, expr.begin, expr.end)
        let annotationTargetType = chirType.TranslateType(expr)
        let varType = types.GetRefTy(annotationTargetType)
        let srcCodeIdentifier = decl.identifier.Val() + ANNOTATION_VAR_POSTFIX + index.toString()
        let globalVar = this.DeclareGlobal(varType, varMangledName,
            srcCodeIdentifier: srcCodeIdentifier, rawMangledName: varMangledName,
            packageName: decl.fullPackageName)
        var extra = WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        arena.wireMetadata.globals[globalVar] = WithAnnotations(arena, extra,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))])
        var row = types.ReadGlobal(globalVar)
        row.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.NO_DEBUG_INFO) |
            ArenaAttr(Attribute.CONST) | ArenaAttr(Attribute.NO_REFLECT_INFO)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        types.SetGlobal(globalVar, row)
        return globalVar
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:969-1001.
    private func CreateInitFuncForAnnotationTargetVar(globalVar: GlobalId): FuncId {
        let mangledName = ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            declarations.FaithfulMangleName(types.ReadString(types.ReadGlobal(globalVar).packageName)) +
            declarations.FaithfulMangleName(types.ReadString(types.ReadGlobal(globalVar).linkageName)) +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
        if (let Some(value) <- deserializedFuncs.get(GLOBAL_VALUE_PREFIX + mangledName)) {
            return value
        }
        let funcType = types.GetFuncTy([], types.GetUnitTy())
        let fn = this.DeclareFunction(funcType, mangledName, srcCodeIdentifier: "",
            rawMangledName: mangledName, packageName: types.ReadString(types.ReadGlobal(globalVar).packageName))
        this.SetFunctionLocation(fn, arena.GlobalLocation(globalVar))
        var row = types.ReadFunction(fn)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_INLINE) |
            ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.INITIALIZER) |
            ArenaAttr(Attribute.NO_DEBUG_INFO) | ArenaAttr(Attribute.CONST)
        row.defined = true
        row.isAnnoInit = true
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        types.SetFunction(fn, row)
        return fn
    }

    private func RequireAnnotation(decl: AstDecl): AstAnnotation {
        if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
            for (annotation in annotations where annotation.kind == AstAnnotationKind.ANNOTATION) {
                return annotation
            }
        }
        throw IllegalStateException("missing annotation declaration")
    }

    func SetAnnotationTargets(customTypeDef: DefId, decl: AstDecl): Unit {
        if (!decl.TestAttr(AstAttribute.IS_ANNOTATION)) {
            return
        }
        var extra = arena.wireMetadata.defs.get(customTypeDef) ?? WireDeclExtra()
        extra.annotationFlag = true
        let anno = RequireAnnotation(decl)
        if (anno.args.isEmpty()) {
            extra.annotationTargets = None
        } else {
            let target = TranslatorAST.RequireExpr(anno.args[0].expr, "annotation targets")
            let array = (target as AstArrayLit) ?? throw IllegalStateException("expected annotation target array")
            let children = array.children
            let vars = ArrayList<GlobalId>()
            let owner = (decl as AstClassDecl) ?? throw IllegalStateException("expected annotation class")
            for (index in 0..children.size) {
                let globalVar = CreateAnnotationTargetVar(owner, children[index], index)
                vars.add(globalVar)
                let initFunc = CreateInitFuncForAnnotationTargetVar(globalVar)
                this.SetGlobalInit(globalVar, initFunc)
                initFuncsForConstVar.add(initFunc)
                annotationTargets.add((globalVar, children[index]))
            }
            extra.annotationTargets = Some(types.StoreDeclarationIds(vars.toArray()))
        }
        arena.wireMetadata.defs[customTypeDef] = extra
    }

    func TranslateAnnotationRelatedDecls(arena: ChirArenaPackage): Unit {
        for ((global, expr) in annotationTargets) {
            EmitInitializer(arena, types.ReadGlobal(global).initializer, { trans => trans.LowerAnnotationTarget(global, expr) })
        }
        for ((decl, factory) in annoFactoryFuncs) {
            let span = arena.wireMetadata.funcs[factory].annotations
            let instances = ArrayList<GlobalId>()
            for (i in 0..span.len) {
                let entry = arena.wireMetadata.annotations[span.start + i]
                if (entry.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                    instances.add(all: DeclarationIds(types, ArenaSpan.Unpack(entry.bits)))
                }
            }
            EmitInitializer(arena, factory, { trans => trans.LowerAnnotationFactory(instances) }, unitSlot: false)
            var index = 0
            let annotations = decl.annotationsArray ?? throw IllegalStateException("missing annotation expressions")
            for (expr in annotations.children) {
                if (isComputingAnnos && expr.TestAttr(AstAttribute.NO_REFLECT_INFO)) { continue }
                let global = instances[index]
                let fn = types.ReadGlobal(global).initializer
                EmitInitializer(arena, fn, { trans => trans.LowerAnnotationInstance(global, expr) })
                AddInitStep(arena.initFunc, { trans => trans.CallInitializer(fn) })
                index++
            }
            CJC_ASSERT(index == instances.size)
        }
    }
}
