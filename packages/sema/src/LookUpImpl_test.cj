package cjcj::sema

import cjcj::ast.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ModalPropertyLookupTest {
    @TestCase
    func abstractPropertyParticipatesInModalOverrideResolution(): Unit {
        let manager = TypeManager()
        let owner = ClassDecl()
        let ownerBody = ClassBody()
        owner.body = Some(ownerBody)
        owner.SetTy(manager.GetClassTy(owner, []))
        let abstractProp = PropDecl()
        abstractProp.identifier = SrcIdentifier("value")
        abstractProp.isVar = true
        abstractProp.resolvedMode = ASTMode.HALF
        abstractProp.outerDecl = Some(owner)
        abstractProp.EnableAttr(Attribute.ABSTRACT)
        ownerBody.decls.add(abstractProp)

        let parent = InterfaceDecl()
        let parentBody = InterfaceBody()
        parent.body = Some(parentBody)
        let parentTy = manager.GetInterfaceTy(parent, [])
        parent.SetTy(parentTy)
        let inherited = RefType()
        inherited.SetTy(parentTy)
        owner.inheritedTypes.add(inherited)
        let concreteProp = PropDecl()
        concreteProp.identifier = abstractProp.identifier
        concreteProp.isVar = true
        concreteProp.getters.add(FuncDecl())
        concreteProp.setters.add(FuncDecl())
        concreteProp.outerDecl = Some(parent)
        parentBody.decls.add(concreteProp)

        for (isSetter in [false, true]) {
            let info = LookupInfo(isSetter: isSetter, lookupExtend: false)
            let overloads = FieldLookup(manager, Some(owner), "value", info: info)
            @Expect(overloads.contains(abstractProp))
            @Expect(overloads.contains(concreteProp))
        }

        concreteProp.resolvedMode = ASTMode.HALF
        let overridden = FieldLookup(manager, Some(owner), "value", info: LookupInfo(lookupExtend: false))
        @Assert(overridden.size, 1)
        @Expect(overridden.contains(concreteProp))
    }
}
