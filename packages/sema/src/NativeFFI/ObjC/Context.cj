package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.Decl
import cjcj::basic.DiagnosticEngine
import cjcj::sema.TypeManager

public class TypeCheckContext {
    public let target: Decl
    public let diag: DiagnosticEngine
    public let typeMapper: TypeMapper
    public let typeManager: TypeManager

    public init(target: Decl, diag: DiagnosticEngine, typeMapper: TypeMapper, typeManager: TypeManager) {
        this.target = target
        this.diag = diag
        this.typeMapper = typeMapper
        this.typeManager = typeManager
    }
}
