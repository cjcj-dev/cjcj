package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::basic.{DEFAULT_POSITION, DiagKindRefactor, DiagnosticEngine}
import cjcj::modules.SemaImportManager
import cjcj::sema.NativeFFI.TyOf
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, OBJ_C_BLOCK_IDENT, OBJ_C_FUNC_IDENT,
    OBJ_C_LANG_PACKAGE_IDENT, OBJ_C_POINTER_IDENT}
import std.collection.HashMap
import std.sync.Mutex

private let INTEROPLIB_PACKAGE_NAME: String = "objc.internal"
private let INTEROPLIB_OBJ_C_ID: String = "ObjCId"
private let INTEROPLIB_NATIVE_OBJ_C_ID: String = "NativeObjCId"
private let INTEROPLIB_NATIVE_OBJ_C_ID_MARKER: String = "NativeObjCIdMarker"
private let INTEROPLIB_NATIVE_OBJ_C_ID_MARKER_INSTANCE: String = "__NATIVE_OBJC_ID_MARKER"
private let INTEROPLIB_NATIVE_OBJ_C_SEL: String = "NativeObjCSel"
private let INTEROPLIB_NATIVE_OBJ_C_SUPER_PTR: String = "NativeObjCSuperPtr"
private let INTEROPLIB_NATIVE_OBJ_C_CLASS: String = "NativeObjCClass"
private let INTEROPLIB_REGISTRY_ID: String = "RegistryId"
private let INTEROPLIB_OBJ_C_UNREACHABLE_CODE_EXCEPTION: String = "ObjCUnreachableCodeException"
private let INTEROPLIB_OBJ_C_OPTIONAL_METHOD_UNIMPLEMENTED_EXCEPTION: String = "ObjCOptionalMethodUnimplementedException"
private let INTEROPLIB_OBJ_C_INIT_EXCEPTION: String = "ObjCInitException"
private let INTEROPLIB_OBJ_C_STATIC_METHOD_CALL_ON_INTERFACE_EXCEPTION: String = "ObjCStaticMethodCallOnInterfaceException"
private let INTEROPLIB_NATIVE_BLOCK_ABI: String = "NativeBlockABI"
private let INTEROPLIB_CANGJIE_BLOCK_ABI: String = "CangjieBlockABI"
private let INTEROPLIB_OBJ_C_GET_FROM_REGISTRY_BY_NATIVE_HANDLE: String = "getFromRegistryByNativeHandle"
private let INTEROPLIB_OBJ_C_GET_FROM_REGISTRY_BY_ID: String = "getFromRegistryById"
private let INTEROPLIB_OBJ_C_PUT_TO_REGISTRY: String = "putToRegistry"
private let INTEROPLIB_OBJ_C_REMOVE_FROM_REGISTRY: String = "removeFromRegistry"
private let INTEROPLIB_OBJ_C_ALLOC: String = "objCAlloc"
private let INTEROPLIB_OBJ_C_WITH_AUTORELEASE_POOL: String = "withAutoreleasePool"
private let INTEROPLIB_OBJ_C_WITH_AUTORELEASE_POOL_OBJ: String = "withAutoreleasePoolObj"
private let INTEROPLIB_OBJ_C_REGISTER_NAME: String = "registerName"
private let INTEROPLIB_OBJ_C_GET_INSTANCE_VARIABLE_OBJ: String = "getInstanceVariableObj"
private let INTEROPLIB_OBJ_C_SET_INSTANCE_VARIABLE_OBJ: String = "setInstanceVariableObj"
private let INTEROPLIB_OBJ_C_GET_INSTANCE_VARIABLE: String = "getInstanceVariable"
private let INTEROPLIB_OBJ_C_SET_INSTANCE_VARIABLE: String = "setInstanceVariable"
private let INTEROPLIB_OBJ_C_GET_CLASS: String = "getClass"
private let INTEROPLIB_OBJ_C_GET_PROTOCOL: String = "getProtocol"
private let INTEROPLIB_OBJ_C_GET_SUPER_CLASS: String = "getSuperClass"
private let INTEROPLIB_OBJ_C_WITH_OBJ_C_SUPER: String = "withObjCSuper"
private let INTEROPLIB_OBJ_C_MSG_SEND: String = "objCMsgSend"
private let INTEROPLIB_OBJ_C_MSG_SEND_SUPER: String = "objCMsgSendSuper"
private let INTEROPLIB_OBJ_C_RELEASE: String = "objCRelease"
private let INTEROPLIB_OBJ_C_RESPONSE_TO_SELECTOR: String = "respondsToSelector"
private let INTEROPLIB_OBJ_C_AUTO_RELEASE: String = "objCAutorelease"
private let INTEROPLIB_OBJ_C_RETAIN: String = "objCRetain"
private let INTEROPLIB_FORWARDER_MUTEX: String = "ForwarderMutex"
private let MUTEX_LOCK_IDENT: String = "lock"
private let MUTEX_UNLOCK_IDENT: String = "unlock"
private let INTEROPLIB_OBJC_STORE_LAMBDA_AS_BLOCK: String = "registerCangjieLambdaAsBlock"
private let INTEROPLIB_OBJC_GET_LAMBDA_FROM_BLOCK: String = "getCangjieLambdaFromBlock"
private let INTEROPLIB_OBJ_C_OBJECT_GET_CLASS: String = "objectGetClass"
private let INTEROPLIB_OBJ_C_IS_KIND_OF_CLASS: String = "isKindOfClass"
private let INTEROPLIB_OBJ_C_CONFORMS_TO_PROTOCOL: String = "conformsToProtocol"
private let INTEROPLIB_OBJ_C_CONVERT_TO_NSSTRING: String = "convertToNSString"
private let INTEROPLIB_OBJ_C_DESCRIPTION_AS_STRING: String = "descriptionAsString"
private let INTEROPLIB_OBJ_C_RETAIN_AUTORELEASED_RETURN_VALUE: String = "objCRetainAutoreleasedReturnValue"
private let OBJ_C_FUNC_GET_FPOINTER: String = "unsafeGetFunctionPointer"
private let OBJ_C_BLOCK_GET_ABI_POINTER: String = "unsafeGetNativeABIPointer"

private enum DeclLookup<T> { Unresolved | Missing | Found(T) }

private class DeclCache {
    private let entries = HashMap<String, DeclLookup<Decl>>()
    private let mutex = Mutex()

    func Resolve<T>(key: String, lookup: () -> Option<T>): Option<T> where T <: Decl {
        synchronized(mutex) {
            match (entries.get(key) ?? DeclLookup<Decl>.Unresolved) {
                case Found(decl) => return decl as T
                case Missing => return None
                case Unresolved =>
                    let result = lookup()
                    if (let Some(decl) <- result) {
                        entries[key] = DeclLookup<Decl>.Found(decl)
                    } else {
                        entries[key] = DeclLookup<Decl>.Missing
                    }
                    return result
            }
        }
    }
}

private func GetMemberOfDecl<Owner, T>(decl: Option<Owner>, pred: (T) -> Bool): Option<T>
    where Owner <: Decl, T <: Decl {
    CJC_NULLPTR_CHECK(decl)
    for (member in decl.getOrThrow().GetMemberDeclPtrs()) {
        if (let Some(candidate) <- (member as T) && pred(candidate)) { return candidate }
    }
    return None
}

private func IsUnaryConstructor(fn: FuncDecl): Bool {
    let body = fn.funcBody ?? return false
    return fn.TestAttr(Attribute.CONSTRUCTOR) && body.paramLists[0].params.size == 1
}

public class InteropLibBridge {
    private let importManager: SemaImportManager
    private let diag: DiagnosticEngine
    // Member resolution can import its owner. Keep the two locks distinct and local to this bridge.
    private let imports = DeclCache()
    private let members = DeclCache()

    public init(importManager: SemaImportManager, diag: DiagnosticEngine) {
        this.importManager = importManager
        this.diag = diag
    }

    private func GetInteropLibDecl<T>(ident: String, kind: ASTKind): Option<T> where T <: Decl {
        return GetImportedDecl<T>(INTEROPLIB_PACKAGE_NAME, ident, kind)
    }

    private func GetObjCLangDecl<T>(ident: String, kind: ASTKind): Option<T> where T <: Decl {
        return GetImportedDecl<T>(OBJ_C_LANG_PACKAGE_IDENT, ident, kind)
    }

    private func GetImportedDecl<T>(pkg: String, ident: String, kind: ASTKind): Option<T> where T <: Decl {
        let key = pkg + "." + ident
        return imports.Resolve<T>(key, { =>
            if (let Some(decl) <- importManager.GetImportedDecl<Decl>(pkg, ident)) {
                CJC_ASSERT(decl.astKind == kind)
                return decl as T
            }
            let name = if (pkg == INTEROPLIB_PACKAGE_NAME) { key } else { ident }
            diag.DiagnoseRefactor(DiagKindRefactor.sema_member_not_imported, DEFAULT_POSITION, name).Emit()
            return None
        })
    }

    public func GetForwarderMutexDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_FORWARDER_MUTEX, ASTKind.TYPE_ALIAS_DECL)
    }

    public func GetForwarderMutexTy(): Option<Ty> {
        let decl = GetForwarderMutexDecl()
        CJC_NULLPTR_CHECK(decl)
        let typeNode = decl.getOrThrow().typeNode
        CJC_NULLPTR_CHECK(typeNode)
        return typeNode.getOrThrow().GetTy()
    }

    private func GetMutexMember(name: String, pred: (FuncDecl) -> Bool): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(INTEROPLIB_FORWARDER_MUTEX + "." + name, { =>
            let result = GetMemberOfDecl(Ty.GetDeclOfTy(GetForwarderMutexTy()), pred)
            CJC_NULLPTR_CHECK(result)
            return result
        })
    }

    public func GetMutexLock(): Option<FuncDecl> {
        return GetMutexMember(MUTEX_LOCK_IDENT, { fn => fn.identifier.Val() == MUTEX_LOCK_IDENT })
    }

    public func GetMutexUnlock(): Option<FuncDecl> {
        return GetMutexMember(MUTEX_UNLOCK_IDENT, { fn => fn.identifier.Val() == MUTEX_UNLOCK_IDENT })
    }

    public func GetMutexConstructor(): Option<FuncDecl> {
        return GetMutexMember("init", { fn => fn.TestAttr(Attribute.CONSTRUCTOR) })
    }

    public func GetNativeObjCIdDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_NATIVE_OBJ_C_ID, ASTKind.TYPE_ALIAS_DECL)
    }
    public func GetNativeObjCIdMarkerDecl(): Option<StructDecl> {
        return GetInteropLibDecl<StructDecl>(INTEROPLIB_NATIVE_OBJ_C_ID_MARKER, ASTKind.STRUCT_DECL)
    }

    public func GetNativeObjCIdMarkerInstance(): Option<VarDecl> {
        return GetInteropLibDecl<VarDecl>(INTEROPLIB_NATIVE_OBJ_C_ID_MARKER_INSTANCE, ASTKind.VAR_DECL)
    }

    public func GetNativeObjCIdMarkerTy(): Option<Ty> {
        return GetNativeObjCIdMarkerDecl().getOrThrow().GetTy()
    }

    public func GetObjCIdDecl(): Option<InterfaceDecl> {
        return GetObjCLangDecl<InterfaceDecl>(INTEROPLIB_OBJ_C_ID, ASTKind.INTERFACE_DECL)
    }
    public func GetNativeObjCIdTy(): Option<Ty> {
        let decl = GetNativeObjCIdDecl()
        CJC_NULLPTR_CHECK(decl)
        let typeNode = decl.getOrThrow().typeNode
        CJC_NULLPTR_CHECK(typeNode)
        return typeNode.getOrThrow().GetTy()
    }
    public func GetNativeObjCSelDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_NATIVE_OBJ_C_SEL, ASTKind.TYPE_ALIAS_DECL)
    }
    public func GetNativeObjCClassDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_NATIVE_OBJ_C_CLASS, ASTKind.TYPE_ALIAS_DECL)
    }
    public func GetNativeObjCClassTy(): Option<Ty> {
        let decl = GetNativeObjCClassDecl()
        CJC_NULLPTR_CHECK(decl)
        let typeNode = decl.getOrThrow().typeNode
        CJC_NULLPTR_CHECK(typeNode)
        return typeNode.getOrThrow().GetTy()
    }
    public func GetNativeObjCSuperPtrDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_NATIVE_OBJ_C_SUPER_PTR, ASTKind.TYPE_ALIAS_DECL)
    }
    public func GetNativeObjCSuperPtrTy(): Option<Ty> {
        let decl = GetNativeObjCSuperPtrDecl()
        CJC_NULLPTR_CHECK(decl)
        let typeNode = decl.getOrThrow().typeNode
        CJC_NULLPTR_CHECK(typeNode)
        return typeNode.getOrThrow().GetTy()
    }
    public func GetRegistryIdDecl(): Option<TypeAliasDecl> {
        return GetInteropLibDecl<TypeAliasDecl>(INTEROPLIB_REGISTRY_ID, ASTKind.TYPE_ALIAS_DECL)
    }
    public func GetSetRegistryIdDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>("setRegistryId", ASTKind.FUNC_DECL)
    }
    public func GetGetRegistryIdDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>("getRegistryId", ASTKind.FUNC_DECL)
    }
    public func GetRegistryIdTy(): Option<Ty> {
        let decl = GetRegistryIdDecl()
        CJC_NULLPTR_CHECK(decl)
        let typeNode = decl.getOrThrow().typeNode
        CJC_NULLPTR_CHECK(typeNode)
        return typeNode.getOrThrow().GetTy()
    }
    public func GetObjCUnreachableCodeExceptionDecl(): Option<ClassDecl> {
        return GetInteropLibDecl<ClassDecl>(INTEROPLIB_OBJ_C_UNREACHABLE_CODE_EXCEPTION, ASTKind.CLASS_DECL)
    }
    public func GetObjCOptionalMethodUnimplementedExceptionDecl(): Option<ClassDecl> {
        return GetObjCLangDecl<ClassDecl>(INTEROPLIB_OBJ_C_OPTIONAL_METHOD_UNIMPLEMENTED_EXCEPTION,
            ASTKind.CLASS_DECL)
    }
    public func GetObjCInitException(): Option<ClassDecl> {
        return GetObjCLangDecl<ClassDecl>(INTEROPLIB_OBJ_C_INIT_EXCEPTION, ASTKind.CLASS_DECL)
    }
    public func GetObjCStaticMethodCallOnIntefaceExceptionDecl(): Option<ClassDecl> {
        return GetInteropLibDecl<ClassDecl>(INTEROPLIB_OBJ_C_STATIC_METHOD_CALL_ON_INTERFACE_EXCEPTION,
            ASTKind.CLASS_DECL)
    }
    public func GetGetFromRegistryByNativeHandleDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_FROM_REGISTRY_BY_NATIVE_HANDLE,
            ASTKind.FUNC_DECL)
    }
    public func GetGetFromRegistryByIdDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_FROM_REGISTRY_BY_ID, ASTKind.FUNC_DECL)
    }
    public func GetPutToRegistryDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_PUT_TO_REGISTRY, ASTKind.FUNC_DECL)
    }
    public func GetRemoveFromRegistryDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_REMOVE_FROM_REGISTRY, ASTKind.FUNC_DECL)
    }
    public func GetAllocDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_ALLOC, ASTKind.FUNC_DECL)
    }
    public func GetWithAutoreleasePoolDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_WITH_AUTORELEASE_POOL, ASTKind.FUNC_DECL)
    }
    public func GetWithAutoreleasePoolObjDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_WITH_AUTORELEASE_POOL_OBJ, ASTKind.FUNC_DECL)
    }
    public func GetRegisterNameDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_REGISTER_NAME, ASTKind.FUNC_DECL)
    }
    public func GetGetInstanceVariableObjDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_INSTANCE_VARIABLE_OBJ, ASTKind.FUNC_DECL)
    }
    public func GetSetInstanceVariableObjDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_SET_INSTANCE_VARIABLE_OBJ, ASTKind.FUNC_DECL)
    }
    public func GetGetInstanceVariableDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_INSTANCE_VARIABLE, ASTKind.FUNC_DECL)
    }
    public func GetSetInstanceVariableDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_SET_INSTANCE_VARIABLE, ASTKind.FUNC_DECL)
    }
    public func GetGetClassDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_CLASS, ASTKind.FUNC_DECL)
    }
    public func GetGetProtoDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_PROTOCOL, ASTKind.FUNC_DECL)
    }
    public func GetGetSuperClassDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_GET_SUPER_CLASS, ASTKind.FUNC_DECL)
    }
    public func GetObjCMsgSendDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_MSG_SEND, ASTKind.FUNC_DECL)
    }
    public func GetObjCMsgSendSuperDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_MSG_SEND_SUPER, ASTKind.FUNC_DECL)
    }
    public func GetObjCReleaseDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_RELEASE, ASTKind.FUNC_DECL)
    }
    public func GetObjCRespondsToSelectorDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_RESPONSE_TO_SELECTOR, ASTKind.FUNC_DECL)
    }
    public func GetObjCRetainDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_RETAIN, ASTKind.FUNC_DECL)
    }
    public func GetObjCAutoReleaseDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_AUTO_RELEASE, ASTKind.FUNC_DECL)
    }
    public func GetWithObjCSuperDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_WITH_OBJ_C_SUPER, ASTKind.FUNC_DECL)
    }
    public func GetObjCIsKindOfClassDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_IS_KIND_OF_CLASS, ASTKind.FUNC_DECL)
    }
    public func GetObjCConformsToProtocolDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_CONFORMS_TO_PROTOCOL, ASTKind.FUNC_DECL)
    }
    public func GetConvertToNSStringDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_CONVERT_TO_NSSTRING, ASTKind.FUNC_DECL)
    }
    public func GetDescriptionAsStringDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_DESCRIPTION_AS_STRING, ASTKind.FUNC_DECL)
    }
    public func GetObjCRetainAutoreleasedReturnValue(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_RETAIN_AUTORELEASED_RETURN_VALUE,
            ASTKind.FUNC_DECL)
    }

    public func GetObjCPointerDecl(): Option<StructDecl> {
        return GetObjCLangDecl<StructDecl>(OBJ_C_POINTER_IDENT, ASTKind.STRUCT_DECL)
    }
    public func GetObjCFuncDecl(): Option<StructDecl> {
        return GetObjCLangDecl<StructDecl>(OBJ_C_FUNC_IDENT, ASTKind.STRUCT_DECL)
    }
    public func GetObjCBlockDecl(): Option<ClassDecl> {
        return GetObjCLangDecl<ClassDecl>(OBJ_C_BLOCK_IDENT, ASTKind.CLASS_DECL)
    }

    public func GetObjCPointerConstructor(): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(OBJ_C_POINTER_IDENT + ".init", { =>
            GetMemberOfDecl(GetObjCPointerDecl(), IsUnaryConstructor)
        })
    }

    public func GetObjCPointerPointerField(): Option<VarDecl> {
        return members.Resolve<VarDecl>(OBJ_C_POINTER_IDENT + ".pointer", { =>
            GetMemberOfDecl(GetObjCPointerDecl(), { field: VarDecl => TyOf(field).IsPointer() })
        })
    }

    public func GetObjCFuncConstructor(): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(OBJ_C_FUNC_IDENT + ".init", { =>
            GetMemberOfDecl(GetObjCFuncDecl(), IsUnaryConstructor)
        })
    }

    public func GetObjCFuncFPointerAccessor(): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(OBJ_C_FUNC_IDENT + "." + OBJ_C_FUNC_GET_FPOINTER, { =>
            GetMemberOfDecl(GetObjCFuncDecl(), { fn: FuncDecl => fn.identifier.Val() == OBJ_C_FUNC_GET_FPOINTER })
        })
    }

    private func GetBlockConstructor(abi: String): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(OBJ_C_BLOCK_IDENT + ".init." + abi, { =>
            GetObjCBlockConstructorByABIName(this, abi)
        })
    }

    public func GetObjCBlockConstructorFromObjC(): Option<FuncDecl> {
        return GetBlockConstructor(INTEROPLIB_NATIVE_BLOCK_ABI)
    }

    public func GetObjCBlockConstructorFromCangjie(): Option<FuncDecl> {
        return GetBlockConstructor(INTEROPLIB_CANGJIE_BLOCK_ABI)
    }

    private func GetBlockAccessor(name: String): Option<FuncDecl> {
        return members.Resolve<FuncDecl>(OBJ_C_BLOCK_IDENT + "." + name, { =>
            GetMemberOfDecl(GetObjCBlockDecl(), { fn: FuncDecl => fn.identifier.Val() == name })
        })
    }

    public func GetObjCBlockFPointerAccessor(): Option<FuncDecl> {
        return GetBlockAccessor(OBJ_C_FUNC_GET_FPOINTER)
    }

    public func GetObjCBlockAbiPointerAccessor(): Option<FuncDecl> {
        return GetBlockAccessor(OBJ_C_BLOCK_GET_ABI_POINTER)
    }

    public func GetNativeBlockABIDecl(): Option<StructDecl> { return GetInteropLibDecl<StructDecl>(INTEROPLIB_NATIVE_BLOCK_ABI, ASTKind.STRUCT_DECL) }
    public func GetCangjieBlockABIDecl(): Option<StructDecl> { return GetInteropLibDecl<StructDecl>(INTEROPLIB_CANGJIE_BLOCK_ABI, ASTKind.STRUCT_DECL) }
    public func GetObjCStoreLambdaAsBlockDecl(): Option<FuncDecl> { return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJC_STORE_LAMBDA_AS_BLOCK, ASTKind.FUNC_DECL) }
    public func GetObjCGetLambdaFromBlockDecl(): Option<FuncDecl> { return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJC_GET_LAMBDA_FROM_BLOCK, ASTKind.FUNC_DECL) }
    public func GetObjectGetClassDecl(): Option<FuncDecl> {
        return GetInteropLibDecl<FuncDecl>(INTEROPLIB_OBJ_C_OBJECT_GET_CLASS, ASTKind.FUNC_DECL)
    }
    public func IsInteropLibAccessible(importManager: SemaImportManager): Bool { return importManager.GetPackageDecl(INTEROPLIB_PACKAGE_NAME).isSome() }
    public func IsInteropLibAccessible(): Bool { return IsInteropLibAccessible(importManager) }

}

private func GetObjCBlockConstructorByABIName(bridge: InteropLibBridge,
    abiTypeName: String): Option<FuncDecl> {
    let outer = bridge.GetObjCBlockDecl()
    CJC_NULLPTR_CHECK(outer)
    for (member in outer.getOrThrow().body.getOrThrow().decls) {
        if (let Some(funcDecl) <- (member as FuncDecl)) {
            if (!funcDecl.TestAttr(Attribute.CONSTRUCTOR)) { continue }
            let body = funcDecl.funcBody ?? continue
            if (body.paramLists.size != 1 || body.paramLists[0].params.size != 1) { continue }
            let paramTy = TyOf(body.paramLists[0].params[0])
            if (!paramTy.IsPointer()) { continue }
            let decl = Ty.GetDeclOfTy(paramTy.typeArgs[0])
            CJC_NULLPTR_CHECK(decl)
            if (decl.getOrThrow().identifier.Val() == abiTypeName) { return funcDecl }
        }
    }
    CJC_ABORT()
    return None
}
