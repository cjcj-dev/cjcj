package cjcj::chir

import std.collection.*
import cjcj::utils.{CJC_ASSERT, OverflowStrategy}

public class CHIRBuilder {
    // Pass workers use the shared type interner. The context denies mutable
    // package access for the duration of their callbacks.
    public let context: CHIRContext
    private var markAsCompileTimeValue: Bool = false
    private let threadIdx: Int64
    private var canPublish: () -> Bool = { => false }
    private var workerPackage: Option<Package> = None
    var bodyMethods: Option<BodyMethodIndex> = None
    private let functionWorker: Bool
    private let deferPackagePublication: Bool
    private var allocatedValues: ArrayList<Value> = ArrayList<Value>()
    private var allocatedStructs: ArrayList<StructDef> = ArrayList<StructDef>()
    private var allocatedClasses: ArrayList<ClassDef> = ArrayList<ClassDef>()
    private var allocatedEnums: ArrayList<EnumDef> = ArrayList<EnumDef>()
    private var allocatedExtends: ArrayList<ExtendDef> = ArrayList<ExtendDef>()
    private var allocatedPtrInFuncOrLambda: HashMap<Int64, ArrayList<Base>> = HashMap<Int64, ArrayList<Base>>()

    public init(context: CHIRContext, threadIdx!: Int64 = 0, deferPackagePublication!: Bool = false,
        functionWorker!: Bool = false) {
        this.context = context
        this.threadIdx = threadIdx
        this.functionWorker = functionWorker
        this.deferPackagePublication = deferPackagePublication || functionWorker
    }

    // Borrow the publication destination on the owner, before the context closes
    // mutable package access. Workers receive only the read side of the join gate.
    func FunctionWorkerFactory(canPublish: () -> Bool): (Int64) -> CHIRBuilder {
        RequirePackageOwner()
        let pkg = context.GetCurPackage()
        return { w =>
            let worker = CHIRBuilder(context, threadIdx: w, functionWorker: true)
            worker.workerPackage = pkg
            worker.canPublish = canPublish
            worker
        }
    }

    private func RequirePackageOwner(): Unit {
        if (functionWorker) { throw IllegalStateException("function worker cannot mutate package definitions") }
    }

    public func GetChirContext(): CHIRContext {
        return context
    }

    public func GetAllCustomTypes(): HashSet<Type> {
        let result = HashSet<Type>()
        for ((_, bucket) in context.dynamicAllocatedTys) {
            for (ty in bucket) {
                if (let Some(customTy) <- (ty as CustomType)) {
                    result.add(customTy)
                }
            }
        }
        for ((_, bucket) in context.constAllocatedTys) {
            for (ty in bucket) {
                if (let Some(customTy) <- (ty as CustomType)) {
                    result.add(customTy)
                }
            }
        }
        return result
    }

    public func GetStructType(packageName: String, name: String,
        genericType!: ArrayList<String> = ArrayList<String>()): Option<StructType> {
        return context.GetStructType(packageName, name, genericType: genericType)
    }

    public func GetZeroSizedTy(): VArrayType {
        return context.GetVArrayTy(context.GetInt8Ty(), 0u64)
    }

    public func CreatePackage(name: String): Package {
        RequirePackageOwner()
        let pkg = Package(name)
        context.SetCurPackage(pkg)
        return pkg
    }

    public func CreateStructDef(packageName: String, identifier: String): StructDef {
        RequirePackageOwner()
        let def = StructDef(packageName, "_" + identifier)
        allocatedStructs.add(def)
        return def
    }

    public func CreateClassDef(packageName: String, identifier: String, isClass!: Bool = true): ClassDef {
        RequirePackageOwner()
        let chirIdentifier = if (identifier.startsWith("$")) { identifier } else { "_" + identifier }
        let def = ClassDef(packageName, chirIdentifier, isClass: isClass)
        allocatedClasses.add(def)
        return def
    }

    public func CreateClassDef(packageName: String, identifier: String, srcCodeIdentifier: String,
        isClass!: Bool = true): ClassDef {
        RequirePackageOwner()
        let chirIdentifier = if (identifier.startsWith("$")) { identifier } else { "_" + identifier }
        let def = ClassDef(packageName, chirIdentifier, srcCodeIdentifier, isClass: isClass)
        allocatedClasses.add(def)
        return def
    }

    public func CreateEnumDef(packageName: String, identifier: String): EnumDef {
        RequirePackageOwner()
        let def = EnumDef(packageName, "_" + identifier)
        allocatedEnums.add(def)
        return def
    }

    public func CreateExtendDef(packageName: String, identifier: String): ExtendDef {
        RequirePackageOwner()
        let def = ExtendDef(packageName, "_" + identifier)
        allocatedExtends.add(def)
        return def
    }

    public func CreateStruct(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isImported: Bool): StructDef {
        RequirePackageOwner()
        let def = StructDef(packageName, "@" + mangledName, srcCodeIdentifier)
        allocatedStructs.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedStruct(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddStruct(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateClass(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isClass: Bool, isImported: Bool): ClassDef {
        RequirePackageOwner()
        let def = ClassDef(packageName, "@" + mangledName, srcCodeIdentifier, isClass: isClass)
        allocatedClasses.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedClass(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddClass(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateEnum(loc: DebugLocation, srcCodeIdentifier: String, mangledName: String,
        packageName: String, isImported: Bool, isNonExhaustive: Bool): EnumDef {
        RequirePackageOwner()
        let def = EnumDef(packageName, "@" + mangledName, srcCodeIdentifier)
        def.SetNonExhaustive(isNonExhaustive)
        allocatedEnums.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedEnum(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddEnum(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateExtend(loc: DebugLocation, mangledName: String, packageName: String,
        isImported: Bool, genericParams: ArrayList<GenericType>): ExtendDef {
        RequirePackageOwner()
        let def = ExtendDef(packageName, "@" + mangledName)
        for (genericParam in genericParams) {
            def.AddGenericTypeParam(genericParam)
        }
        allocatedExtends.add(def)
        if (let Some(pkg) <- context.GetCurPackage()) {
            if (isImported) {
                pkg.AddImportedExtend(def)
                def.EnableAttr(Attribute.IMPORTED)
            } else {
                pkg.AddExtend(def)
            }
        }
        def.SetDebugLocation(loc)
        return def
    }

    public func CreateFunction(funcType: FuncType, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = "",
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()): Function {
        let fn = Function(funcType, GLOBAL_VALUE_PREFIX + identifier, srcCodeIdentifier, rawMangledName, packageName,
            genericTypeParams: genericTypeParams)
        allocatedValues.add(fn)
        if (!deferPackagePublication) {
            if (let Some(pkg) <- context.GetCurPackage()) { pkg.AddGlobalFunc(fn) }
        }
        return fn
    }

    public func CreateGlobalVar(ty: Type, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = ""): GlobalVar {
        let globalVar = GlobalVar(ty, GLOBAL_VALUE_PREFIX + identifier, srcCodeIdentifier, rawMangledName, packageName)
        allocatedValues.add(globalVar)
        if (!deferPackagePublication) { context.GetCurPackage().getOrThrow().AddGlobalVar(globalVar) }
        return globalVar
    }

    public func CreateBlockGroup(identifier: String): BlockGroup {
        let group = BlockGroup(identifier)
        StoreAllocatedPtrInFuncOrLambda(group)
        return group
    }

    public func CreateBlockGroup(fn: Function): BlockGroup {
        return CreateBlockGroup(fn.GenerateBlockGroupId().toString())
    }

    public func CreateBlock(identifier: String, parentGroup: Option<BlockGroup>): Block {
        let block = Block(identifier, parentGroup)
        if (let Some(group) <- block.GetFuncOrLambdaBody()) {
            StoreAllocatedPtrInFuncOrLambda(group, ptr: Some(block))
        }
        return block
    }

    public func CreateBlock(parentGroup: BlockGroup): Block {
        let fn = parentGroup.GetTopLevelFunc() ??
            throw IllegalArgumentException("block parent group has no top-level function")
        let block = CreateBlock("#${fn.GenerateBlockId()}", parentGroup)
        if (markAsCompileTimeValue) {
            block.EnableAttr(Attribute.CONST)
        }
        return block
    }

    public func SplitBlock(separator: Expression): (Block, Block) {
        let block1 = separator.GetParentBlock() ??
            throw IllegalArgumentException("split separator has no parent block")
        let parentGroup = block1.GetParentBlockGroup() ??
            throw IllegalArgumentException("split block has no parent block group")
        let block2 = CreateBlock(parentGroup)
        let expressions = block1.GetExpressions()
        var separatorIdx: Int64 = 0
        while (separatorIdx < expressions.size && !refEq(expressions[separatorIdx], separator)) {
            separatorIdx++
        }
        if (separatorIdx == expressions.size) {
            return (block1, block2)
        }
        separator.RemoveSelfFromBlock()
        // Unlike the C++ intrusive list, ArrayList removal shifts the suffix.
        // Detach that suffix once, then perform MoveTo's parent/CFG updates in
        // order without rescanning and shifting the old block for each member.
        let sourceExpressions = block1.GetExpressionsRef()
        sourceExpressions.remove(separatorIdx..sourceExpressions.size)
        let goTo = CreateGoTo(block2, block1)
        block1.AppendExpression(goTo)
        var idx = separatorIdx + 1
        while (idx < expressions.size) {
            let expr = expressions[idx]
            expr.SetInBlock(false)
            if (let Some(term) <- expr.AsTerminator()) {
                for (successor in term.GetSuccessors()) {
                    successor.RemovePredecessor(block1)
                }
                block2.AppendTerminator(term)
            } else {
                block2.AppendExprOnly(expr)
                expr.SetParent(block2)
            }
            idx++
        }
        return (block1, block2)
    }

    public func CreateParameter(ty: Type, loc: DebugLocation, ownerFunc: Function): Parameter {
        let param = Parameter(ty, "%${ownerFunc.GenerateLocalId()}", Some(ownerFunc))
        param.EnableAttr(Attribute.READONLY)
        param.SetDebugLocation(loc)
        allocatedValues.add(param)
        return param
    }

    public func CreateParameter(ty: Type, loc: DebugLocation, ownerLambda: Lambda): Parameter {
        let topFunc = ownerLambda.GetTopLevelFunc() ??
            throw IllegalArgumentException("lambda parameter owner has no top-level function")
        let param = Parameter(ty, "%${topFunc.GenerateLocalId()}", ownerLambda)
        param.EnableAttr(Attribute.READONLY)
        param.SetDebugLocation(loc)
        allocatedValues.add(param)
        return param
    }

    public func SetCompileTimeValueMark(val: Bool): Unit {
        markAsCompileTimeValue = val
    }

    public func GetCompileTimeValueMark(): Bool {
        return markAsCompileTimeValue
    }

    public func UpdateTypeInCorePackage(): Unit {
        RequirePackageOwner()
        context.SetObjectTy(context.SearchObjectTyInPackage())
        context.SetAnyTy(context.SearchAnyTyInPackage())
    }

    // A lowering worker owns these allocations until its ordered join. Package indices are
    // immutable during body translation; publication is performed by the joining thread.
    public func GetUnpublishedValues(): ArrayList<Value> {
        return allocatedValues
    }

    public func PublishPackageValues(): Unit {
        RequirePackageOwner()
        if (!deferPackagePublication) { return }
        let pkg = context.GetCurPackage().getOrThrow()
        for (value in allocatedValues) {
            if (let Some(fn) <- (value as Function)) { pkg.AddGlobalFunc(fn) }
            if (let Some(gv) <- (value as GlobalVar)) { pkg.AddGlobalVar(gv) }
        }
    }

    // Package definitions and their vtables have a single owner. Function passes can
    // allocate values and body nodes, which the join publishes in input order.
    func FinishFunction(): Option<() -> Unit> {
        if (allocatedValues.isEmpty() && allocatedPtrInFuncOrLambda.isEmpty()) { return None }
        let values = allocatedValues
        let bodies = allocatedPtrInFuncOrLambda
        allocatedValues = ArrayList<Value>()
        allocatedPtrInFuncOrLambda = HashMap<Int64, ArrayList<Base>>()
        return Some({ =>
            if (functionWorker && !canPublish()) {
                throw IllegalStateException("worker builder cannot publish to Package before parallel join")
            }
            let destination = if (functionWorker) { workerPackage } else { context.GetCurPackage() }
            if (let Some(pkg) <- destination) {
                for (v in values) {
                    if (let Some(fn) <- (v as Function)) { pkg.AddGlobalFunc(fn) }
                    if (let Some(gv) <- (v as GlobalVar)) { pkg.AddGlobalVar(gv) }
                }
            }
            context.GetAllocatedValues().add(all: values)
            context.MergeAllocatedPtrInFuncOrLambdaOwned(bodies)
        })
    }

    func WithReplacementAllocations(replace: () -> Bool): Bool {
        RequirePackageOwner()
        let previousValues = allocatedValues
        let previousStructs = allocatedStructs
        let previousClasses = allocatedClasses
        let previousEnums = allocatedEnums
        let previousExtends = allocatedExtends
        let previousPtrInFuncOrLambda = allocatedPtrInFuncOrLambda
        let previousMark = markAsCompileTimeValue
        var committed = false
        try {
            allocatedValues = ArrayList<Value>()
            allocatedStructs = ArrayList<StructDef>()
            allocatedClasses = ArrayList<ClassDef>()
            allocatedEnums = ArrayList<EnumDef>()
            allocatedExtends = ArrayList<ExtendDef>()
            allocatedPtrInFuncOrLambda = HashMap<Int64, ArrayList<Base>>()
            committed = replace()
            return committed
        } finally {
            if (!committed) {
                allocatedValues = previousValues
                allocatedStructs = previousStructs
                allocatedClasses = previousClasses
                allocatedEnums = previousEnums
                allocatedExtends = previousExtends
                allocatedPtrInFuncOrLambda = previousPtrInFuncOrLambda
                markAsCompileTimeValue = previousMark
            }
        }
    }

    public func MergeAllocatedInstance(): Unit {
        RequirePackageOwner()
        if (!allocatedValues.isEmpty()) {
            context.GetAllocatedValues().add(all: allocatedValues)
            allocatedValues.clear()
        }
        if (!allocatedStructs.isEmpty()) {
            context.GetAllocatedStructs().add(all: allocatedStructs)
            allocatedStructs.clear()
        }
        if (!allocatedClasses.isEmpty()) {
            context.GetAllocatedClasses().add(all: allocatedClasses)
            allocatedClasses.clear()
        }
        if (!allocatedEnums.isEmpty()) {
            context.GetAllocatedEnums().add(all: allocatedEnums)
            allocatedEnums.clear()
        }
        if (!allocatedExtends.isEmpty()) {
            context.GetAllocatedExtends().add(all: allocatedExtends)
            allocatedExtends.clear()
        }
        if (!allocatedPtrInFuncOrLambda.isEmpty()) {
            let bodies = allocatedPtrInFuncOrLambda
            allocatedPtrInFuncOrLambda = HashMap<Int64, ArrayList<Base>>()
            context.MergeAllocatedPtrInFuncOrLambdaOwned(bodies)
        }
    }

    internal func AllocatedPtrMapRefForTest(): HashMap<Int64, ArrayList<Base>> {
        return allocatedPtrInFuncOrLambda
    }

    private func StoreAllocatedPtrInFuncOrLambda(bg: BlockGroup, ptr!: Option<Base> = None): Unit {
        if (let Some(ptrs) <- allocatedPtrInFuncOrLambda.get(bg.nodeId)) {
            if (let Some(allocatedPtr) <- ptr) {
                ptrs.add(allocatedPtr)
            }
        } else {
            let ptrs = ArrayList<Base>()
            if (let Some(allocatedPtr) <- ptr) {
                ptrs.add(allocatedPtr)
            }
            allocatedPtrInFuncOrLambda[bg.nodeId] = ptrs
        }
    }

    public func CreateLocalVar(ty: Type, identifier: String, expr: Option<Expression>): LocalVar {
        let local = LocalVar(ty, identifier, expr)
        if (let Some(ownerExpr) <- expr) {
            StoreAllocatedPtrInFuncOrLambda(ownerExpr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(local))
        }
        return local
    }

    public func CreateLiteralValue<T>(literal: T, resultTy: Type): T where T <: LiteralValue {
        literal.SetType(resultTy)
        allocatedValues.add(literal)
        return literal
    }

    // Like upstream CHIRBuilder, creation sets ownership but does not insert into a block.
    // Callers append the result or move it into position after constructing the whole group.
    public func CreateExpression(kind: ExprKind, resultTy: Option<Type>, operands: ArrayList<Value>,
        parent: Block): Expression {
        let expr = Expression(kind, operands, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        if (let Some(ty) <- resultTy) {
            let localName = "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}"
            CreateLocalVar(ty, localName, expr)
        }
        return expr
    }

    public func CreateUnaryExpression(kind: ExprKind, resultTy: Type, operand: Value, parent: Block,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): UnaryExpression {
        let expr = UnaryExpression(kind, operand, parent, overflowStrategy: overflowStrategy)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateBinaryExpression(kind: ExprKind, resultTy: Type, left: Value, right: Value,
        parent: Block, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): BinaryExpression {
        let expr = BinaryExpression(kind, left, right, parent, overflowStrategy: overflowStrategy)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateConstant(resultTy: Type, literal: LiteralValue, parent: Block): Constant {
        literal.SetType(resultTy)
        let expr = Constant(literal, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    // Official CHIRBuilder::WithModal (CHIRBuilder.h:45-48 @63bf237b).
    public func WithModal(ty: Type, modal: ModalInfo): Type {
        return context.WithModal(ty, modal)
    }

    public func CreateAllocate(resultTy: Type, allocatedTy: Type, parent: Block): Allocate {
        let expr = Allocate(allocatedTy, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateLoad(resultTy: Type, location: Value, parent: Block): Load {
        let expr = Load(location, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateStore(value: Value, location: Value, parent: Block): Store {
        let expr = Store(value, location, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(context.GetUnitTy(), "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGetElementRef(resultTy: Type, location: Value, path: ArrayList<UInt64>,
        parent: Block): GetElementRef {
        let expr = GetElementRef(location, path, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGetElementByName(resultTy: Type, location: Value, names: ArrayList<String>,
        parent: Block): GetElementByName {
        let expr = GetElementByName(location, names, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateStoreElementRef(value: Value, location: Value, path: ArrayList<UInt64>,
        parent: Block): StoreElementRef {
        let expr = StoreElementRef(value, location, path, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(context.GetUnitTy(), "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateStoreElementByName(value: Value, location: Value, names: ArrayList<String>,
        parent: Block): StoreElementByName {
        let expr = StoreElementByName(value, location, names, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(context.GetUnitTy(), "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateApply(resultTy: Type, callee: Value, callContext: FuncCallContext, parent: Block): Apply {
        let expr = Apply(callee, callContext, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateInvoke(resultTy: Type, callContext: InvokeCallContext, parent: Block): Invoke {
        let expr = Invoke(callContext, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateInvokeStatic(resultTy: Type, callContext: InvokeCallContext, parent: Block): InvokeStatic {
        let expr = InvokeStatic(callContext, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGetRTTI(resultTy: Type, value: Value, parent: Block): GetRTTI {
        let expr = GetRTTI(value, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGetRTTIStatic(resultTy: Type, ty: Type, parent: Block): GetRTTIStatic {
        let expr = GetRTTIStatic(ty, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateClassStaticCast(resultTy: Type, source: Value, parent: Block): ClassStaticCast {
        let expr = ClassStaticCast(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateNumericCast(resultTy: Type, source: Value, parent: Block,
        overflowStrategy!: OverflowStrategy): NumericCast {
        let expr = NumericCast(source, parent, overflowStrategy: overflowStrategy)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateInstanceOf(resultTy: Type, value: Value, ty: Type, parent: Block): InstanceOf {
        let expr = InstanceOf(value, ty, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateBox(resultTy: Type, source: Value, parent: Block): Box {
        let expr = Box(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateUnBoxToValue(resultTy: Type, source: Value, parent: Block): UnBoxToValue {
        let expr = UnBoxToValue(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateCastToGeneric(resultTy: Type, source: Value, parent: Block): CastToGeneric {
        let expr = CastToGeneric(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateCastToConcrete(resultTy: Type, source: Value, parent: Block): CastToConcrete {
        let expr = CastToConcrete(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateUnBoxToRef(resultTy: Type, source: Value, parent: Block): UnBoxToRef {
        let expr = UnBoxToRef(source, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateTuple(resultTy: Type, values: ArrayList<Value>, parent: Block): Tuple {
        let expr = Tuple(values, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateField(resultTy: Type, value: Value, path: ArrayList<UInt64>, parent: Block): Field {
        let expr = Field(value, path, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateFieldByName(resultTy: Type, value: Value, names: ArrayList<String>, parent: Block): FieldByName {
        let expr = FieldByName(value, names, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateRawArrayAllocate(resultTy: Type, elementTy: Type, size: Value,
        parent: Block): RawArrayAllocate {
        let expr = RawArrayAllocate(elementTy, size, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateRawArrayLiteralInit(resultTy: Type, rawArray: Value, elements: ArrayList<Value>,
        parent: Block): RawArrayLiteralInit {
        let expr = RawArrayLiteralInit(rawArray, elements, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateRawArrayInitByValue(resultTy: Type, rawArray: Value, size: Value, initValue: Value,
        parent: Block): RawArrayInitByValue {
        let expr = RawArrayInitByValue(rawArray, size, initValue, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateVArray(resultTy: Type, elements: ArrayList<Value>, parent: Block): `VArray` {
        let expr = `VArray`(elements, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateVArrayBuilder(resultTy: Type, size: Value, item: Value, initFunc: Value,
        parent: Block): VArrayBuilder {
        let expr = VArrayBuilder(size, item, initFunc, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateExclave(parent: Block): Exclave {
        let expr = Exclave(parent)
        StoreAllocatedPtrInFuncOrLambda(parent.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        return expr
    }

    public func CreateRegionBoundary(kind: ExprKind, parent: Block): Expression {
        CJC_ASSERT(kind == ExprKind.START_REGION || kind == ExprKind.END_REGION)
        return CreateExpression(kind, context.GetUnitTy(), ArrayList<Value>(), parent)
    }

    public func CreateGetException(resultTy: Type, parent: Block): GetException {
        let expr = GetException(parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateIntrinsic(resultTy: Type, callContext: IntrisicCallContext, parent: Block): Intrinsic {
        let expr = Intrinsic(callContext, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateDebug(resultTy: Type, value: Value, srcCodeIdentifier: String, parent: Block): Debug {
        let expr = Debug(value, srcCodeIdentifier, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateSpawn(resultTy: Type, value: Value, parent: Block): Spawn {
        let expr = Spawn(value, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateSpawn(resultTy: Type, value: Value, arg: Value, parent: Block): Spawn {
        let expr = Spawn(value, arg, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateForInRange(resultTy: Type, inductionVar: Value, loopCondVar: Value, parent: Block): ForInRange {
        let expr = ForInRange(inductionVar, loopCondVar, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateForInIter(resultTy: Type, inductionVar: Value, loopCondVar: Value, parent: Block): ForInIter {
        let expr = ForInIter(inductionVar, loopCondVar, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateForInClosedRange(resultTy: Type, inductionVar: Value, loopCondVar: Value,
        parent: Block): ForInClosedRange {
        let expr = ForInClosedRange(inductionVar, loopCondVar, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGetInstantiateValue(resultTy: Type, value: Value, instantiatedTypes: ArrayList<Type>,
        parent: Block): GetInstantiateValue {
        let expr = GetInstantiateValue(value, instantiatedTypes, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateLambda(resultTy: Type, funcTy: FuncType, parent: Block, isLocalFunc!: Bool = false,
        identifier!: String = "", srcCodeIdentifier!: String = "",
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()): Lambda {
        let expr = Lambda(funcTy, parent, isLocalFunc: isLocalFunc, identifier: identifier,
            srcCodeIdentifier: srcCodeIdentifier, genericTypeParams: genericTypeParams)
        expr.ConnectOperandsAndGroups()
        let bg = parent.GetFuncOrLambdaBody().getOrThrow()
        StoreAllocatedPtrInFuncOrLambda(bg, ptr: Some(expr))
        let res = LocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        StoreAllocatedPtrInFuncOrLambda(bg, ptr: Some(res))
        return expr
    }

    public func CreateLambda(resultTy: Type, operands: ArrayList<Value>, body: BlockGroup, parent: Block): Lambda {
        let expr = Lambda(operands, body, parent)
        expr.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(expr.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(expr))
        CreateLocalVar(resultTy, "%${expr.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", expr)
        return expr
    }

    public func CreateGoTo(target: Block, parent: Block): GoTo {
        let term = GoTo(target, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateBranch(cond: Value, trueBlock: Block, falseBlock: Block, parent: Block): Branch {
        let term = Branch(cond, trueBlock, falseBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateMultiBranch(cond: Value, defaultBlock: Block, vals: ArrayList<UInt64>,
        succs: ArrayList<Block>, parent: Block): MultiBranch {
        let term = MultiBranch(cond, defaultBlock, vals, succs, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateExit(value: Option<Value>, parent: Block): Exit {
        let term = Exit(value, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateRaiseException(value: Value, parent: Block): RaiseException {
        let term = RaiseException(value, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateRaiseException(value: Value, exceptionBlock: Block, parent: Block): RaiseException {
        let term = RaiseException(value, exceptionBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        return term
    }

    public func CreateTryApply(resultTy: Type, callee: Value, callContext: FuncCallContext,
        successBlock: Block, errorBlock: Block, parent: Block): TryApply {
        let term = TryApply(callee, callContext, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryInvoke(resultTy: Type, callContext: InvokeCallContext, successBlock: Block,
        errorBlock: Block, parent: Block): TryInvoke {
        let term = TryInvoke(callContext, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryInvokeStatic(resultTy: Type, callContext: InvokeCallContext, successBlock: Block,
        errorBlock: Block, parent: Block): TryInvokeStatic {
        let term = TryInvokeStatic(callContext, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryUnaryExpression(resultTy: Type, opKind: ExprKind, operand: Value, successBlock: Block,
        errorBlock: Block, parent: Block): TryUnaryExpression {
        let term = TryUnaryExpression(ToUnaryExprKind(opKind), operand, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryBinaryExpression(resultTy: Type, opKind: ExprKind, left: Value, right: Value,
        successBlock: Block, errorBlock: Block, parent: Block): TryBinaryExpression {
        let term = TryBinaryExpression(ToBinaryExprKind(opKind), left, right, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryNumericCast(resultTy: Type, source: Value, successBlock: Block, errorBlock: Block,
        parent: Block): TryNumericCast {
        let term = TryNumericCast(source, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryIntrinsic(resultTy: Type, callContext: IntrisicCallContext, successBlock: Block,
        errorBlock: Block, parent: Block): TryIntrinsic {
        let term = TryIntrinsic(callContext, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryAllocate(resultTy: Type, allocatedTy: Type, successBlock: Block, errorBlock: Block,
        parent: Block): TryAllocate {
        let term = TryAllocate(allocatedTy, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTryRawArrayAllocate(resultTy: Type, elementTy: Type, size: Value,
        successBlock: Block, errorBlock: Block, parent: Block): TryRawArrayAllocate {
        let term = TryRawArrayAllocate(elementTy, size, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTrySpawn(resultTy: Type, value: Value, successBlock: Block, errorBlock: Block,
        parent: Block): TrySpawn {
        let term = TrySpawn(value, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }

    public func CreateTrySpawn(resultTy: Type, value: Value, arg: Value, successBlock: Block,
        errorBlock: Block, parent: Block): TrySpawn {
        let term = TrySpawn(value, arg, successBlock, errorBlock, parent)
        term.ConnectOperandsAndGroups()
        StoreAllocatedPtrInFuncOrLambda(term.GetFuncOrLambdaBody().getOrThrow(), ptr: Some(term))
        CreateLocalVar(resultTy, "%${term.GetTopLevelFunc().getOrThrow().GenerateLocalId()}", term)
        return term
    }
}
