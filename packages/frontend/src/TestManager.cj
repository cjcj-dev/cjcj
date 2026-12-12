package cjcj::frontend

import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.SemaImportManager
import cjcj::sema.TypeManager as FaithfulSemaTypeManager
import cjcj::sema.Test.TestManager as RealTestManager
import std.collection.ArrayList
import cjcj::ast.Package

public class TestManager {
    private let impl: RealTestManager

    public init(importManager: SemaImportManager, typeManager: FaithfulSemaTypeManager,
        diag: BasicDiagnosticEngine, compilationOptions: GlobalOptions) {
        impl = RealTestManager(importManager, typeManager, diag, compilationOptions)
    }

    public func MarkDeclsForTestIfNeeded(pkgs: ArrayList<Package>): Unit {
        impl.MarkDeclsForTestIfNeeded(pkgs)
    }

    public func PrepareToMock(pkgs: ArrayList<Package>): Unit {
        for (pkg in pkgs) {
            impl.PrepareToMock(pkg)
        }
    }

    // The GenericInstantiation mock hooks need the sema TestManager directly (the
    // sema.GenericInstantiation package cannot see this frontend wrapper).
    public func GetImpl(): RealTestManager {
        return impl
    }
}
