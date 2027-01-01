package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::modules.SemaImportManager
import cjcj::sema.{CreateInitCall, CreateThrowException, FindInitDecl, GenerateTypeMapping, TypeManager, TypeSubst}
import cjcj::utils.{CJC_ASSERT, DynamicCast, GetRootPackageName, OBJECT_NAME, UNITTEST_MOCK_INTERNAL_PACKAGE_NAME}

private let CREATE_MOCK_FUNC_NAME: String = "createMock"
private let CREATE_SPY_FUNC_NAME: String = "createSpy"
private let REQUIRE_MOCK_OBJ_NAME: String = "requireMockObject"
let HAS_DEFAULT_VALUE_FOR_STUB_INTERFACE_NAME: String = "HasDefaultValueForStub"
private let ILLEGAL_MOCK_CALL_EXCEPTION_NAME: String = "IllegalMockCallException"
private let MOCKED_DECL_SUFFIX: String = "$Mocked"
let FIELD_NAME_TO_STORE_HANDLER: String = "handler"
let FIELD_NAME_TO_STORE_OBJ_TO_SPY: String = "objectToSpyOn"

private func GetDeclFromMockPackage<T>(importManager: SemaImportManager, identifier: String): Option<T> where T <: Decl {
    let decl = importManager.GetImportedDecl(UNITTEST_MOCK_INTERNAL_PACKAGE_NAME, identifier) ?? return None
    return DynamicCast<T>(decl)
}

public func IsDeclAccessibleForMock(currentPackage: Package, decl: Decl): Bool {
    if (decl.TestAttr(Attribute.PUBLIC)) {
        return true
    }
    if (decl.TestAttr(Attribute.PRIVATE)) {
        return false
    }
    return decl.fullPackageName == currentPackage.fullPackageName
}

public enum MockKind {
    | PLAIN_MOCK
    | SPY
    | NOT_MOCK
}

private func MockKindIndex(kind: MockKind): Int64 {
    return match (kind) {
        case MockKind.PLAIN_MOCK => 0
        case MockKind.SPY => 1
        case MockKind.NOT_MOCK => 2
    }
}

extend MockKind <: Equatable<MockKind> {
    public operator func ==(right: MockKind): Bool {
        return MockKindIndex(this) == MockKindIndex(right)
    }

    public operator func !=(right: MockKind): Bool {
        return !(this == right)
    }
}

// C++: Sema/Test/MockManager.h:31-34.
public class GeneratedClassResult {
    public let classDecl: ClassDecl
    public let generated: Bool

    public init(classDecl: ClassDecl, generated: Bool) {
        this.classDecl = classDecl
        this.generated = generated
    }
}

// Resolve once per load. A compilation can import only part of the mock
// library, so each declaration is required only when its feature is used.
class MockLibrary {
    let callHandlerDecl: Option<InterfaceDecl>
    let mockedInterfaceDecl: Option<InterfaceDecl>
    let parameterInfoDecl: Option<StructDecl>
    let declIdDecl: Option<StructDecl>
    let funcInfoDecl: Option<StructDecl>
    let callDecl: Option<StructDecl>
    let onCallEnumDecl: Option<EnumDecl>
    let declKindEnumDecl: Option<EnumDecl>
    let hasDefaultValueForStubDecl: Option<InterfaceDecl>
    let noDefaultValueForMockException: Option<ClassDecl>
    let mockReturnValueTypeMismatchException: Option<ClassDecl>
    let requireMockObject: Option<FuncDecl>
    let mockZeroValueDecl: Option<StructDecl>

    init(importManager: SemaImportManager) {
        callHandlerDecl = GetDeclFromMockPackage<InterfaceDecl>(importManager, "CallHandler")
        mockedInterfaceDecl = GetDeclFromMockPackage<InterfaceDecl>(importManager, "Mocked")
        parameterInfoDecl = GetDeclFromMockPackage<StructDecl>(importManager, "ParameterInfo")
        declIdDecl = GetDeclFromMockPackage<StructDecl>(importManager, "DeclId")
        funcInfoDecl = GetDeclFromMockPackage<StructDecl>(importManager, "FuncInfo")
        callDecl = GetDeclFromMockPackage<StructDecl>(importManager, "Call")
        onCallEnumDecl = GetDeclFromMockPackage<EnumDecl>(importManager, "OnCall")
        declKindEnumDecl = GetDeclFromMockPackage<EnumDecl>(importManager, "DeclKind")
        hasDefaultValueForStubDecl =
            GetDeclFromMockPackage<InterfaceDecl>(importManager, HAS_DEFAULT_VALUE_FOR_STUB_INTERFACE_NAME)
        noDefaultValueForMockException =
            GetDeclFromMockPackage<ClassDecl>(importManager, "NoDefaultValueForMockException")
        mockReturnValueTypeMismatchException =
            GetDeclFromMockPackage<ClassDecl>(importManager, "MockReturnValueTypeMismatchException")
        requireMockObject = GetDeclFromMockPackage<FuncDecl>(importManager, REQUIRE_MOCK_OBJ_NAME)
        mockZeroValueDecl = GetDeclFromMockPackage<StructDecl>(importManager, "MockZeroValue")
    }
}

public class MockManager {
    let typeManager: TypeManager
    let importManager: SemaImportManager
    let mockUtils: MockUtils

    let mockedClassDecls: HashMap<Decl, ClassDecl> = HashMap<Decl, ClassDecl>()
    let instantiationCounters: HashMap<Decl, Int64> = HashMap<Decl, Int64>()
    let defaultForTypePresence: HashMap<Decl, Bool> = HashMap<Decl, Bool>()

    private var loadedLibrary: Option<MockLibrary> = None

    prop library: MockLibrary {
        get() { loadedLibrary ?? throw IllegalStateException("mock library has not been loaded") }
    }

    prop hasCallHandler: Bool {
        get() { loadedLibrary.flatMap({ lib => lib.callHandlerDecl }).isSome() }
    }

    public init(importManager: SemaImportManager, typeManager: TypeManager, mockUtils: MockUtils) {
        this.typeManager = typeManager
        this.importManager = importManager
        this.mockUtils = mockUtils
    }

    public func LoadMockLibDecls(): Unit {
        loadedLibrary = MockLibrary(importManager)
    }

    public static func IsMockClass(decl: Decl): Bool {
        return decl.astKind == ASTKind.CLASS_DECL && decl.TestAttr(Attribute.GENERATED_TO_MOCK)
    }

    public static func GetMockKind(callExpr: CallExpr): MockKind {
        if (callExpr.callKind != CallKind.CALL_INTRINSIC_FUNCTION) {
            return MockKind.NOT_MOCK
        }
        let fn = callExpr.resolvedFunction ?? return MockKind.NOT_MOCK
        if (fn.fullPackageName != UNITTEST_MOCK_INTERNAL_PACKAGE_NAME) { return MockKind.NOT_MOCK }
        let name = fn.identifier.Val()
        if (name == CREATE_MOCK_FUNC_NAME) { return MockKind.PLAIN_MOCK }
        if (name == CREATE_SPY_FUNC_NAME) { return MockKind.SPY }
        return MockKind.NOT_MOCK
    }

    public static func IsMockCall(callExpr: CallExpr): Bool {
        return GetMockKind(callExpr) != MockKind.NOT_MOCK
    }

    // C++: Sema/Test/MockManager.cpp:415-422.
    public static func CreateIllegalMockCallException(curFile: File, typeMgr: TypeManager,
        importMgr: SemaImportManager): ThrowExpr {
        let exceptionDecl = GetDeclFromMockPackage<ClassDecl>(importMgr, ILLEGAL_MOCK_CALL_EXCEPTION_NAME) ??
            throw IllegalStateException("missing IllegalMockCallException")
        return CreateThrowException(exceptionDecl, ArrayList<Expr>(), curFile, typeMgr)
    }

    // C++: Sema/Test/MockManager.cpp:397-413.
    public static func CreateInitCallOfMockClass(mockClass: ClassDecl, mockCallArgs: ArrayList<FuncArg>,
        typeManager: TypeManager, instTys: ArrayList<Ty>, valueParamTys: ArrayList<Ty>, shareArguments!: Bool = false): CallExpr {
        let initArgs = ArrayList<Expr>()
        for (arg in mockCallArgs) {
            let expr = arg.expr.getOrThrow()
            initArgs.add(if (shareArguments) { expr } else { CloneMockNode(expr) })
        }
        let initDecl = FindInitDecl(mockClass, typeManager, valueParamTys, instTys: instTys) ??
            throw IllegalStateException("missing constructor for " + mockClass.identifier.Val())
        return CreateInitCall(initDecl, initArgs, mockClass.curFile.getOrThrow(), instTys: instTys)
    }

    // C++: Sema/Test/MockManager.cpp:268-282.
    public func WrapWithRequireMockObject(receiverExpr: Expr): Unit {
        let callArgs = ArrayList<FuncArg>()
        callArgs.add(CreateFuncArg(CloneMockNode(receiverExpr)))
        let requireMockObjCall = CallExpr()
        let requireMockObjectDecl = library.requireMockObject.getOrThrow()
        let receiverTy = MockTypeOf(receiverExpr)
        requireMockObjCall.baseFunc = mockUtils.CreateDeclBasedReferenceExpr(
            requireMockObjectDecl, ArrayList<Ty>([receiverTy]),
            REQUIRE_MOCK_OBJ_NAME, receiverExpr.curFile.getOrThrow())
        requireMockObjCall.SetTy(receiverTy)
        requireMockObjCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        requireMockObjCall.resolvedFunction = requireMockObjectDecl
        requireMockObjCall.curFile = receiverExpr.curFile
        requireMockObjCall.args.add(all: callArgs)
        receiverExpr.desugarExpr = requireMockObjCall
    }

    public static func FindMockedClassOf(decl: ClassLikeDecl): Option<ClassDecl> {
        for (subDecl in decl.subDecls) {
            if (IsMockClass(subDecl) && let Some(classDecl) <- (subDecl as ClassDecl)) {
                return Some(classDecl)
            }
        }
        return None
    }

    public static func MockedDeclName(original: ClassLikeDecl, instantiationNumber!: Int64 = 0): String {
        return original.identifier.Val() + MOCKED_DECL_SUFFIX + instantiationNumber.toString()
    }
}

extend MockManager {
    // C++: Sema/Test/MockManager.cpp:156-167.
    private func AddObjectSuperTypeIfNeeded(originalDecl: ClassLikeDecl, mockedDecl: ClassDecl): Unit {
        if (!MockTypeOf(originalDecl).IsInterface()) {
            return
        }
        let objectRef = RefType()
        objectRef.ref.identifier = SrcIdentifier(OBJECT_NAME)
        let objectDecl = mockUtils.objectDecl.getOrThrow()
        objectRef.ref.target = objectDecl
        objectRef.SetTy(MockTypeOf(objectDecl))
        mockedDecl.inheritedTypes.add(objectRef, at: 0)
    }

    // C++: Sema/Test/MockManager.cpp:169-236.
    public func GenerateMockClassIfNeededAndGet(originalDecl: ClassLikeDecl, curPkg: Package,
        mockKind: MockKind): GeneratedClassResult {
        CJC_ASSERT(originalDecl.astKind == ASTKind.CLASS_DECL ||
            originalDecl.astKind == ASTKind.INTERFACE_DECL)

        if (let Some(cached) <- mockedClassDecls.get(originalDecl)) {
            return GeneratedClassResult(cached, false)
        }

        let curFile = curPkg.files[0]
        let mockedDecl = ClassDecl()
        mockUtils.AddGenericIfNeeded(originalDecl, mockedDecl)
        if (mockedDecl.generic.isNone()) {
            mockedDecl.SetTy(typeManager.GetClassTy(mockedDecl, []))
        }

        mockedDecl.moduleName = GetRootPackageName(curPkg.fullPackageName)
        mockedDecl.curFile = curFile
        mockedDecl.fullPackageName = curPkg.fullPackageName
        mockedDecl.identifier = SrcIdentifier(MockedDeclName(originalDecl,
            instantiationNumber: ComputeInstantiationNumberToMangleMockedDecl(originalDecl)))
        let body = ClassBody()
        mockedDecl.body = body
        mockedDecl.linkage = Linkage.INTERNAL
        mockedDecl.EnableAttr(GetAttrByAccessLevel(GetAccessLevel(originalDecl)))
        mockedDecl.EnableAttr(Attribute.OPEN)
        mockedDecl.isMockedDecl = true

        let originalDeclRef = CreateRefType(originalDecl)
        let substitutedOriginalTy = typeManager.GetInstantiatedTy(MockTypeOf(originalDeclRef),
            GenerateTypeMapping(originalDecl, MockTypeOf(mockedDecl).typeArgs))
        originalDeclRef.SetTy(substitutedOriginalTy)
        mockedDecl.inheritedTypes.add(originalDeclRef)
        originalDecl.subDecls.add(mockedDecl)

        let genericSubsts = MockUtils.BuildGenericSubsts(mockedDecl)
        let handlerField = CreateFieldDecl(
            mockedDecl, FIELD_NAME_TO_STORE_HANDLER, MockTypeOf(library.callHandlerDecl.getOrThrow()), curPkg)
        AddMockedInterface(mockedDecl, handlerField)
        body.decls.add(handlerField)
        body.decls.add(CreateFieldDecl(
            mockedDecl, FIELD_NAME_TO_STORE_OBJ_TO_SPY, substitutedOriginalTy, curPkg))
        body.decls.add(CreateConstructorDecl(mockedDecl,
            HashSet<String>([FIELD_NAME_TO_STORE_HANDLER, FIELD_NAME_TO_STORE_OBJ_TO_SPY]), mockKind, curFile))
        body.decls.add(CreateConstructorDecl(mockedDecl,
            HashSet<String>([FIELD_NAME_TO_STORE_HANDLER]), mockKind, curFile))

        AddObjectSuperTypeIfNeeded(originalDecl, mockedDecl)
        AddMockedMembers(originalDecl, mockedDecl, genericSubsts)
        AddCurFile(mockedDecl, file: curFile)

        mockedClassDecls[originalDecl] = mockedDecl
        mockUtils.AttachGeneratedDecl(mockedDecl)
        return GeneratedClassResult(mockedDecl, true)
    }

    // C++: Sema/Test/MockManager.cpp:247-266.
    private func AddMockedMembers(originalDecl: ClassLikeDecl, mockedDecl: ClassDecl,
        classGenericSubsts: ArrayList<TypeSubst>): Unit {
        let foundOverrides = HashSet<Decl>()
        for (superDecl in originalDecl.GetAllSuperDecls()) {
            for (member in superDecl.GetMemberDecls()) {
                if (foundOverrides.contains(member)) {
                    continue
                }
                if (member.identifier.Val().endsWith(MockUtils.defaultAccessorSuffix)) {
                    continue
                }
                FindOverridesInSuperDecl(superDecl, member, foundOverrides)
                AddMockedMemberIfNeeded(mockedDecl, member, classGenericSubsts)
            }
        }
    }

    // C++: Sema/Test/MockManager.cpp:380-395.
    private func ComputeInstantiationNumberToMangleMockedDecl(declToMock: ClassLikeDecl): Int64 {
        let generic = declToMock.genericDecl ?? return 0
        let decl = (generic as ClassLikeDecl) ?? return 0
        let next = (instantiationCounters.get(decl) ?? 0) + 1
        instantiationCounters[decl] = next
        return next
    }
}
