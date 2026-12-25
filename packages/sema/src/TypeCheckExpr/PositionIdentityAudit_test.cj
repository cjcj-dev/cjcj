package cjcj::sema.TypeCheckExpr

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnno
import cjcj::basic.{DiagnosticEngine, Linkage}
import cjcj::option.GlobalOptions
import cjcj::sema.*
import cjcj::sema.LegalityOfUsage.SetFuncBodyCaptureKind

@Test
class PositionIdentityAuditTest {
    @TestCase
    func constEvaluationDoesNotConfuseZeroPosOuterFuncBodyWithInnerLambdaFuncBody(): Unit {
        let pkg = Package("const_zero_pos")
        let file = File()
        file.curPackage = Some(pkg)
        pkg.files.add(file)

        let outerFn = FuncDecl()
        outerFn.isConst = false
        let outerFb = FuncBody()
        outerFb.funcDecl = Some(outerFn)
        outerFn.funcBody = Some(outerFb)

        let constVar = VarDecl()
        constVar.isConst = true
        constVar.identifier = SrcIdentifier("C")
        constVar.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))

        let initBlock = Block()
        initBlock.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))

        let innerLambda = LambdaExpr()
        let innerFb = FuncBody()
        let innerBody = Block()
        innerBody.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        innerFb.body = Some(innerBody)
        innerLambda.funcBody = Some(innerFb)
        innerLambda.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))

        let badRet = ReturnExpr()
        badRet.refFuncBody = Some(outerFb)

        initBlock.body.add(innerLambda)
        initBlock.body.add(badRet)
        constVar.initializer = Some(initBlock)
        file.decls.add(constVar)

        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        CheckConstEvaluation(pkg, diag)
        @Expect(diag.GetStoredDiags().size, 1)
    }

    @TestCase
    func declAttributeCheckerSkipsNestedZeroPosNominalDecl(): Unit {
        let outerClass = ClassDecl()
        let outerBody = ClassBody()
        outerClass.body = Some(outerBody)

        let staticSubClass = ClassDecl()
        staticSubClass.EnableAttr(Attribute.STATIC)
        let subBody = ClassBody()
        staticSubClass.body = Some(subBody)
        outerBody.decls.add(staticSubClass)

        let leafClass = ClassDecl()
        let leafBody = ClassBody()
        let leafMethod = FuncDecl()
        leafBody.decls.add(leafMethod)
        leafClass.body = Some(leafBody)
        subBody.decls.add(leafClass)

        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        let _ = CheckDeclAttributesForDecl(outerClass, diag)
        @Expect(!leafMethod.TestAttr(Attribute.STATIC))
    }

    @TestCase
    func deprecatedContextDoesNotExitEarlyOnZeroPosSiblingNode(): Unit {
        let oldFn = FuncDecl()
        oldFn.identifier = SrcIdentifier("oldFn")
        oldFn.fullPackageName = "dep_zero_pos"
        let oldAnno = Annotation()
        oldAnno.kind = AstAnno.DEPRECATED
        oldFn.annotations.add(oldAnno)
        let oldFb = FuncBody()
        oldFb.paramLists.add(FuncParamList())
        oldFn.funcBody = Some(oldFb)

        let callerFn = FuncDecl()
        callerFn.identifier = SrcIdentifier("callerFn")
        callerFn.fullPackageName = "dep_zero_pos"
        let callerAnno = Annotation()
        callerAnno.kind = AstAnno.DEPRECATED
        callerFn.annotations.add(callerAnno)

        let callerFb = FuncBody()
        callerFb.paramLists.add(FuncParamList())
        let callerBlock = Block()
        callerBlock.body.add(Node(ASTKind.FUNC_DECL))
        let useOld = CreateRefExpr("oldFn")
        useOld.ref.target = Some(oldFn)
        callerBlock.body.add(useOld)
        callerFb.body = Some(callerBlock)
        callerFn.funcBody = Some(callerFb)

        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        TypeCheckReferenceCheckUsageOfDeprecated(diag, TypeManager(), callerFn)
        @Expect(diag.GetStoredDiags().size, 0)
    }

    @TestCase
    func transitiveCapturePreservesDistinctZeroPosCapturedRefs(): Unit {
        let v1 = VarDecl()
        v1.isVar = true
        v1.identifier = SrcIdentifier("v1")
        let v2 = VarDecl()
        v2.isVar = true
        v2.identifier = SrcIdentifier("v2")

        let calleeFn = FuncDecl()
        let calleeFb = FuncBody()
        calleeFb.captureKind = CaptureKind.CAPTURE_VAR
        let r1 = CreateRefExpr("v1")
        r1.ref.target = Some(v1)
        let r2 = CreateRefExpr("v2")
        r2.ref.target = Some(v2)
        calleeFb.capturedVars.add(r1)
        calleeFb.capturedVars.add(r2)
        calleeFn.funcBody = Some(calleeFb)

        let outerFb = FuncBody()
        let outerBlock = Block()
        let callRef = CreateRefExpr("callee")
        callRef.ref.target = Some(calleeFn)
        outerBlock.body.add(CreateCallExpr(callRef, ArrayList<FuncArg>()))
        outerFb.body = Some(outerBlock)

        SetFuncBodyCaptureKind(outerFb)
        @Expect(outerFb.capturedVars.size, 2)
    }

    @TestCase
    func linkageAnalyzerWalksDistinctZeroPosSynthesizedGetters(): Unit {
        let pkg = Package("link_zero_pos")
        let file = File()
        file.curPackage = Some(pkg)
        pkg.files.add(file)

        let makeHelper = { name: String =>
            let fn = FuncDecl()
            fn.identifier = SrcIdentifier(name)
            fn.fullPackageName = "link_zero_pos"
            fn.EnableAttr(Attribute.GLOBAL)
            fn.EnableAttr(Attribute.PRIVATE)
            let fb = FuncBody()
            fb.paramLists.add(FuncParamList())
            fb.body = Some(Block())
            fn.funcBody = Some(fb)
            fn
        }
        let helper1 = makeHelper("helper1")
        let helper2 = makeHelper("helper2")
        file.decls.add(helper1)
        file.decls.add(helper2)

        let box = ClassDecl()
        box.identifier = SrcIdentifier("Box")
        box.fullPackageName = "link_zero_pos"
        box.EnableAttr(Attribute.GLOBAL)
        box.EnableAttr(Attribute.PUBLIC)
        box.EnableAttr(Attribute.GENERIC)
        let boxBody = ClassBody()
        box.body = Some(boxBody)

        let addSynthProp = { propName: String, helper: FuncDecl =>
            let pd = PropDecl()
            pd.identifier = SrcIdentifier(propName)
            pd.fullPackageName = "link_zero_pos"
            pd.outerDecl = Some(box)
            pd.EnableAttr(Attribute.PUBLIC)
            pd.isConst = true

            let getter = FuncDecl()
            getter.identifier = SrcIdentifier("get")
            getter.fullPackageName = "link_zero_pos"
            getter.outerDecl = Some(box)
            getter.propDecl = Some(pd)
            getter.isGetter = true
            getter.isConst = true
            getter.EnableAttr(Attribute.PUBLIC)
            getter.EnableAttr(Attribute.COMPILER_ADD)
            let gFb = FuncBody()
            gFb.paramLists.add(FuncParamList())
            let gBlock = Block()
            let refHelper = CreateRefExpr(helper.identifier.Val())
            refHelper.ref.target = Some(helper)
            gBlock.body.add(refHelper)
            gFb.body = Some(gBlock)
            getter.funcBody = Some(gFb)
            pd.getters.add(getter)
            boxBody.decls.add(pd)
        }
        addSynthProp("first", helper1)
        addSynthProp("second", helper2)
        file.decls.add(box)

        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        AnalyzeFunctionLinkage(pkg, GlobalOptions(), diag)
        @Expect(helper1.linkage == Linkage.EXTERNAL)
        @Expect(helper2.linkage == Linkage.EXTERNAL)
    }

    @TestCase
    func blameSetPreservesDistinctZeroPosSyntheticNodes(): Unit {
        let n1 = CreateRefExpr("a")
        let n2 = CreateRefExpr("b")
        let set = BlameSet()
        set.Add(Blame(src: Some(n1)))
        set.Add(Blame(src: Some(n2)))
        set.Add(Blame(src: Some(n1)))
        @Expect(set.values.size, 2)
    }
}
