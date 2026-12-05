package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import std.collection.ArrayList

// A host binding has no guest storage. Resolve reads, assignments and compound
// assignments through the same property accessors used by ordinary Cangjie code.
public func PrepareWasmJsGlobals(pkg: Package): Unit {
    for (file in pkg.files) {
        for (i in 0..file.decls.size) {
            let original = file.decls[i]
            if (original.astKind != ASTKind.VAR_DECL || !original.TestAttr(Attribute.JS_IMPORT)) { continue }
            let source = (original as VarDecl).getOrThrow()
            let property = PropDecl()
            CopyBasicInfo(source, property)
            property.CloneAttrs(source)
            property.DisableAttr(Attribute.FOREIGN)
            property.DisableAttr(Attribute.C)
            property.identifier = source.identifier
            property.fullPackageName = pkg.fullPackageName
            property.typeNode = source.typeNode
            property.isVar = source.isVar
            property.annotations.add(all: source.annotations)
            for (modifier in source.modifiers where modifier.modifier != TokenKind.FOREIGN) {
                property.modifiers.add(modifier)
            }
            property.getters.add(bindingAccessor(property, true))
            if (source.isVar) { property.setters.add(bindingAccessor(property, false)) }
            file.decls[i] = property
            AddCurFile(property, file: file)
        }
    }
}

private func bindingAccessor(property: PropDecl, getter: Bool): FuncDecl {
    let valueType = (ASTCloner.Clone(property.typeNode.getOrThrow()) as Type).getOrThrow()
    let params = ArrayList<FuncParam>()
    if (!getter) { params.add(CreateFuncParam("value", valueType, None, None)) }
    let result: Type = if (getter) { valueType } else { PrimitiveType("Unit") }
    let body = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), result, None, None)
    let accessor = CreateFuncDecl(if (getter) { "get" } else { "set" }, body, None)
    CopyBasicInfo(property, accessor)
    accessor.CloneAttrs(property)
    accessor.EnableAttr(Attribute.COMPILER_ADD)
    accessor.EnableAttr(Attribute.FOREIGN)
    accessor.EnableAttr(Attribute.C)
    accessor.EnableAttr(Attribute.GLOBAL)
    accessor.propDecl = property
    accessor.isGetter = getter
    accessor.isSetter = !getter
    accessor.fullPackageName = property.fullPackageName
    body.funcDecl = accessor
    body.EnableAttr(Attribute.C)
    return accessor
}
