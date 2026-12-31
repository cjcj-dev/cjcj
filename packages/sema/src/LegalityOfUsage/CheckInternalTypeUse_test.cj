package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, Position, SourceManager}
import cjcj::sema.TypeManager
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CheckInternalTypeUseExtendTest {
    private func makeFunc(name: String, fileId: UInt64, line: Int64, paramTy: Option<Ty>, retTy: Ty,
        attr: Attribute): FuncDecl {
        let fd = FuncDecl()
        fd.identifier = SrcIdentifier(name, name, Position(fileId, line, 1), Position(fileId, line, 5), false)
        fd.begin = Position(fileId, line, 1)
        fd.end = Position(fileId, line, 5)
        fd.EnableAttr(attr)
        let body = FuncBody()
        let paramList = FuncParamList()
        if (let Some(pTy) <- paramTy) {
            let param = FuncParam()
            param.identifier = SrcIdentifier("arg")
            param.SetTy(pTy)
            let pTypeNode = RefType()
            pTypeNode.SetTy(pTy)
            pTypeNode.begin = Position(fileId, line, 6)
            pTypeNode.end = Position(fileId, line, 10)
            param.typeNode = Some(pTypeNode)
            paramList.params.add(param)
        }
        body.paramLists.add(paramList)
        let rTypeNode = RefType()
        rTypeNode.SetTy(retTy)
        rTypeNode.begin = Position(fileId, line, 12)
        rTypeNode.end = Position(fileId, line, 16)
        body.retType = Some(rTypeNode)
        fd.funcBody = Some(body)
        fd.SetTy(retTy)
        return fd
    }

    @TestCase
    func extendImplementingProtectedInterfaceAllowsProtectedSignatureTypes(): Unit {
        let tm = TypeManager()
        let sm = SourceManager()
        let fileId = sm.AddSource(
            "pretty_serialization.cj",
            "extend PrettyText <: Serializable {}\nextend PrettyText {}\n"
        )
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)

        let prettyText = StructDecl()
        prettyText.identifier = SrcIdentifier("PrettyText")
        prettyText.EnableAttr(Attribute.PUBLIC)
        let prettyTy = tm.GetStructTy(prettyText, [])
        prettyText.SetTy(prettyTy)

        let dataModel = ClassDecl()
        dataModel.identifier = SrcIdentifier("DataModel", "DataModel", Position(fileId, 1, 1), Position(fileId, 1, 10), false)
        dataModel.begin = Position(fileId, 1, 1); dataModel.end = Position(fileId, 1, 10)
        dataModel.EnableAttr(Attribute.PROTECTED)
        let dataModelTy = tm.GetClassTy(dataModel, [])
        dataModel.SetTy(dataModelTy)

        let internalHelper = ClassDecl()
        internalHelper.identifier = SrcIdentifier("InternalHelper", "InternalHelper", Position(fileId, 1, 1), Position(fileId, 1, 15), false)
        internalHelper.begin = Position(fileId, 1, 1); internalHelper.end = Position(fileId, 1, 15)
        internalHelper.EnableAttr(Attribute.INTERNAL)
        let internalTy = tm.GetClassTy(internalHelper, [])
        internalHelper.SetTy(internalTy)

        let serializable = InterfaceDecl()
        serializable.identifier = SrcIdentifier("Serializable")
        serializable.EnableAttr(Attribute.PROTECTED)
        let serializableTy = tm.GetInterfaceTy(serializable, [])
        serializable.SetTy(serializableTy)

        let privIface = InterfaceDecl()
        privIface.identifier = SrcIdentifier("PrivIface")
        privIface.EnableAttr(Attribute.PRIVATE)
        let privIfaceTy = tm.GetInterfaceTy(privIface, [])
        privIface.SetTy(privIfaceTy)

        let privType = ClassDecl()
        privType.identifier = SrcIdentifier("PrivType")
        privType.EnableAttr(Attribute.PRIVATE)
        let privTy = tm.GetClassTy(privType, [])
        privType.SetTy(privTy)

        // 1) Public struct implementing protected Serializable<T> with public methods using protected DataModel: ALLOWED.
        let extOk = ExtendDecl()
        extOk.EnableAttr(Attribute.PUBLIC)
        extOk.SetTy(prettyTy)
        let inhSer = RefType()
        inhSer.SetTy(serializableTy)
        extOk.inheritedTypes.add(inhSer)
        extOk.members.add(makeFunc("serializeInternal", fileId, 1, None, dataModelTy, Attribute.PUBLIC))
        extOk.members.add(makeFunc("deserialize", fileId, 1, Some(dataModelTy), prettyTy, Attribute.PUBLIC))
        CheckNominalDeclAccessLevelValidity(extOk, diag)
        @Expect(diag.GetErrorCount(), 0u64)

        // 2) Public struct implementing private interface with public method using private type: ALLOWED.
        let extPriv = ExtendDecl()
        extPriv.EnableAttr(Attribute.PUBLIC)
        extPriv.SetTy(prettyTy)
        let inhPriv = RefType()
        inhPriv.SetTy(privIfaceTy)
        extPriv.inheritedTypes.add(inhPriv)
        extPriv.members.add(makeFunc("privMethod", fileId, 1, Some(privTy), privTy, Attribute.PUBLIC))
        CheckNominalDeclAccessLevelValidity(extPriv, diag)
        @Expect(diag.GetErrorCount(), 0u64)

        // 3) Imported extend must be skipped.
        let extImported = ExtendDecl()
        extImported.EnableAttr(Attribute.PUBLIC)
        extImported.EnableAttr(Attribute.IMPORTED)
        extImported.SetTy(prettyTy)
        extImported.members.add(makeFunc("leakImported", fileId, 1, None, internalTy, Attribute.PUBLIC))
        CheckNominalDeclAccessLevelValidity(extImported, diag)
        @Expect(diag.GetErrorCount(), 0u64)

        // 3b) Non-public (default internal) member in extend using a same-file private type (std.unittest pattern): ALLOWED.
        let extInternalMember = ExtendDecl()
        extInternalMember.EnableAttr(Attribute.INTERNAL)
        extInternalMember.SetTy(internalTy)
        extInternalMember.members.add(makeFunc("toCaseName", fileId, 1, None, privTy, Attribute.INTERNAL))
        CheckNominalDeclAccessLevelValidity(extInternalMember, diag)
        @Expect(diag.GetErrorCount(), 0u64)

        // 4) Protected interface extend exposing an internal type (lower than protected): REJECTED.
        let extBadIface = ExtendDecl()
        extBadIface.EnableAttr(Attribute.PUBLIC)
        extBadIface.SetTy(prettyTy)
        extBadIface.inheritedTypes.add(inhSer)
        extBadIface.members.add(makeFunc("leakInternal", fileId, 1, None, internalTy, Attribute.PUBLIC))
        CheckNominalDeclAccessLevelValidity(extBadIface, diag)
        @Expect(diag.GetErrorCount(), 1u64)

        // 5) Direct exported extend (no inheritedTypes) exposing protected type from public method: REJECTED.
        let extDirectLeak = ExtendDecl()
        extDirectLeak.EnableAttr(Attribute.PUBLIC)
        extDirectLeak.SetTy(prettyTy)
        extDirectLeak.members.add(makeFunc("leakProtected", fileId, 2, None, dataModelTy, Attribute.PUBLIC))
        CheckNominalDeclAccessLevelValidity(extDirectLeak, diag)
        @Expect(diag.GetErrorCount(), 2u64)
    }
}
