package cjcj::chir.translate

import cjcj::chir.*
import cjcj::ast.IsExternalForeign
import std.collection.*
import std.sort.*
import cjcj::utils.{CFFI_FUNC_SUFFIX, CJC_ASSERT, OverflowStrategy}
import cjcj::ast.MonoItem
import cjcj::ast.{ASTKind, TypeSubst}
import cjcj::ast.GetVarsInitializationOrderWithPositions as AstGetVarsInitializationOrderWithPositions
import cjcj::ast.IsInstanceConstructor as AstIsInstanceConstructor
import cjcj::ast.IsCommonWithoutDefault as AstIsCommonWithoutDefault
import cjcj::ast.IsGlobalOrMember as AstIsGlobalOrMember
import cjcj::ast.ASTKindName
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Block as AstBlock
import cjcj::ast.CompNodeByPos as AstCompNodeByPos
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncBody as AstFuncBody
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.LambdaExpr as AstLambdaExpr
import cjcj::ast.MainDecl as AstMainDecl
import cjcj::ast.Node as AstNode
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.HasLocalModifier
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker
import cjcj::ast.WildcardPattern as AstWildcardPattern

extend Translator {
    internal func CreateRoot(): GroupId {
        let group = emit.CreateBlockGroup()
        emit.body.SetRootGroup(group)
        let params = arena.wireMetadata.declarationParams.get(shell) ?? Array<WireParameter>()
        let defaults = types.ReadFunction(shell).defaultHelpers
        for (param in params) {
            let value = emit.CreateParameter(param.typeId, types.DecodeFunctionLocation(param.loc), group)
            state.rootParams.add(value)
            CopySymbolMetadata(value.id, param.name, param.sourceName, param.attrBits, param.attrHigh,
                param.loc, param.annotations)
        }
        for (i in 0..defaults.len) {
            let helper = types.DeclarationIdAt(defaults, i)
            if (helper != ARENA_INVALID_ID) {
                emit.body.SetParameterDefaultValue(state.rootParams[Int64(i)].id, External(helper).id)
            }
        }
        emit.inConstFunc = HasFunctionAttr(types.ReadFunction(shell), Attribute.CONST)
        return group
    }

    func BeginInitializer(unitSlot!: Bool = true): BlockId {
        let group = CreateRoot()
        blockGroupStack.add(group)
        let entry = emit.CreateBlock(group)
        emit.body.SetGroupEntry(group, entry)
        currentBlock = entry
        currentFunc = shell
        if (unitSlot) {
            let unit = pool.GetUnitTy()
            SetGroupReturn(group, emit.CreateAllocate(pool.GetRefTy(unit), unit, entry))
        }
        return entry
    }

    func FinishInitializer(): Unit {
        if (TerminatorOf(CurrentBlock()).isNone()) { emit.CreateExit(None, CurrentBlock()) }
        emit.FlattenForIn()
    }

    func LowerVariableInitializer(decl: AstDecl): Unit {
        if (let Some(variable) <- (decl as AstVarDecl)) {
            let global = External(globalSymbolTable.Get(variable))
            let expr = TranslatorAST.RequireExpr(variable.initializer, "global variable initializer")
            let value = TranslateExprArg(expr, RequireRefBaseType(global))
            CreateAndAppendWrappedStore(value, global, TranslateLocation(variable))
        } else {
            let binding = (decl as AstVarWithPatternDecl).getOrThrow()
            let expr = TranslatorAST.RequireExpr(binding.initializer, "global pattern initializer")
            FlattenVarWithPatternDecl(TranslatorAST.RequirePattern(binding.irrefutablePattern, "global pattern"),
                Some(TranslateASTNode(expr, this).getOrThrow()), isLocalPattern: false)
        }
    }

    func LowerAnnotationTarget(global: GlobalId, expr: AstExpr): Unit {
        let value = TranslateASTNode(expr, this).getOrThrow()
        SetExpressionLocation(emit.CreateStore(value, External(ArenaDeclRef.Global(global)), CurrentBlock()), arena.GlobalLocation(global))
    }

    func GuardPackageInitializer(flag: GlobalId): Unit {
        let boolTy = pool.GetBoolTy()
        let entry = CurrentBlock()
        let done = CreateBlock()
        let run = CreateBlock()
        let global = External(ArenaDeclRef.Global(flag))
        emit.CreateBranch(Load(boolTy, global, entry), done, run, entry)
        emit.CreateExit(None, done)
        currentBlock = run
        MarkInitializerBlock()
        emit.CreateStore(emit.CreateBoolConstant(boolTy, true, run), global, run)
    }

    func MarkInitializerBlock(): Unit {
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.INITIALIZER), 0)
    }

    // A specific package can extend initialization code restored from its common part.
    func ResumeInitializer(): Unit {
        let group = emit.body.RootGroup()
        blockGroupStack.add(group)
        currentFunc = shell
        currentBlock = Entry(group)
        for (block in ArenaGroupBlocks(emit.body, group)) {
            if ((emit.body.ValueAttributes(emit.body.ReadBlock(block).value)[0] & ArenaAttr(Attribute.INITIALIZER)) != 0) {
                currentBlock = block
                break
            }
        }
        if (let Some(term) <- TerminatorOf(CurrentBlock())) { emit.RemoveExpr(term) }
    }

    func Preinitialize(): Unit {
        emit.CreateIntrinsic(pool.GetUnitTy(), IntrinsicKind.PREINITIALIZE, [], [], CurrentBlock())
    }

    private func FindInitializerCall(fn: FuncId): Option<ExprId> {
        var expr = emit.body.ReadBlock(CurrentBlock()).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaKind(emit.body, expr) == ExprKind.APPLY && emit.body.ReadValue(emit.body.Operand(expr, 0)).meta == fn) {
                return expr
            }
            expr = emit.body.ReadLink(expr).next
        }
        return None
    }

    func CallInitializer(fn: FuncId): Unit {
        if (HasFunctionAttr(types.ReadFunction(fn), Attribute.DESERIALIZED) && HasFunctionAttr(types.ReadFunction(shell), Attribute.DESERIALIZED)) {
            if (let Some(expr) <- FindInitializerCall(fn)) {
                emit.body.MoveExpr(expr, CurrentBlock())
                return
            }
        }
        emit.CreateApply(ReturnTypeOf(pool, types.ReadFunction(fn).signature), External(fn), ArenaCallContext(), CurrentBlock())
    }

    func RemoveInitializerCall(fn: FuncId): Unit {
        if (let Some(expr) <- FindInitializerCall(fn)) { emit.RemoveExpr(expr) }
    }

    func InsertAnnotationInitializers(funcs: ArrayList<FuncId>): Unit {
        if (funcs.isEmpty()) { return }
        let block = CurrentBlock()
        var previous = emit.body.ReadBlock(block).firstExpr
        while (previous != ARENA_INVALID_ID) {
            if (ArenaKind(emit.body, previous) == ExprKind.INTRINSIC &&
                ArenaExprWords(emit.body, previous)[1] == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.PREINITIALIZE))) { break }
            previous = emit.body.ReadLink(previous).next
        }
        ArenaRequire(previous != ARENA_INVALID_ID, "package initializer has no PREINITIALIZE")
        for (fn in funcs) {
            let expr = FindInitializerCall(fn) ?? emit.DefExpr(emit.CreateApply(pool.GetUnitTy(),
                External(fn), ArenaCallContext(), block))
            let next = emit.body.ReadLink(previous).next
            if (next != expr) { emit.body.MoveExpr(expr, block, before: next) }
            previous = expr
        }
    }

    func StoreLiteral(global: GlobalId, ty: ChirTypeId, literal: ConstId): Unit {
        emit.CreateStore(emit.CreateConstant(ty, literal, CurrentBlock()), External(ArenaDeclRef.Global(global)), CurrentBlock())
    }

    func LowerAnnotationInstance(global: GlobalId, expr: AstExpr): Unit {
        TranslateSubExprToLoc(expr, Some(External(ArenaDeclRef.Global(global))))
    }

    func LowerAnnotationFactory(instances: ArrayList<GlobalId>): Unit {
        let block = CurrentBlock()
        let intTy = pool.GetInt64Ty()
        let size = emit.CreateIntConstant(intTy, instances.size, block)
        let objectTy = pool.GetRefTy(types.GetObjectTy())
        let raw = emit.CreateRawArrayAllocate(pool.GetRefTy(pool.GetRawArrayTy(objectTy, 1)),
            objectTy, size, block)
        let owner = FindDefinition(arena, "std.core", "Array").getOrThrow()
        let generic = types.ReadDefinition(owner).typeId
        let table = HashMap<ChirTypeId, ChirTypeId>([(pool.TypeArgument(generic, 0), objectTy)])
        let arrayTy = ArenaOptSubstitute(pool, generic, table)
        let address = pool.GetRefTy(arrayTy)
        let result = emit.CreateAllocate(address, arrayTy, block)
        var constructor: Option<FuncId> = None
        for (method in DeclarationIds(types, types.ReadDefinition(owner).methods)) {
            if (IsConstructorRow(types, types.ReadFunction(method)) && ParamTypesOf(pool, types.ReadFunction(method).signature).size == 4) {
                constructor = method
                break
            }
        }
        let initFn = constructor.getOrThrow()
        let zero = emit.CreateIntConstant(intTy, 0, block)
        emit.CreateApply(ArenaOptSubstitute(pool, ReturnTypeOf(pool, types.ReadFunction(initFn).signature), table),
            External(initFn), ArenaCallContext(args: [result, raw, zero, size], thisType: address), block)
        for (i in 0..instances.size) {
            let global = External(ArenaDeclRef.Global(instances[i]))
            let value = Load(RequireRefBaseType(global), global, block)
            emit.CreateStoreElementRef(emit.CreateClassStaticCast(objectTy, value, block), raw, [UInt64(i)], block)
        }
        SetGroupReturn(emit.body.RootGroup(), result)
    }

    func LowerMemberInitializer(decl: AstDecl): Unit {
        let receiver = RootParam(0)
        let entry = CurrentBlock()
        emit.CreateDebug(pool.GetUnitTy(), receiver, "this", entry)
        currentBlock = CreateBlock()
        emit.CreateGoTo(CurrentBlock(), entry)
        if (let Some(field) <- (decl as AstVarDecl)) {
            SetSymbolTable(field.outerDecl.getOrThrow(), receiver)
            let value = TranslateExprArg(field.initializer.getOrThrow())
            let ty = ReturnTypeOf(pool, types.ReadFunction(shell).signature)
            let slot = emit.CreateAllocate(pool.GetRefTy(ty), ty, CurrentBlock())
            let loc = TranslateLocationWithoutScope(types, field.begin, field.end)
            SetExpressionLocation(slot, loc)
            SetGroupReturn(emit.body.RootGroup(), slot)
            SetExpressionLocation(emit.CreateStore(value, slot, CurrentBlock()), loc)
            return
        }
        SetSymbolTable(decl, receiver)
        let members = HashMap<String, FuncId>()
        let def = types.ReadDefinition(chirTy.GetGlobalNominalCache(decl))
        for (id in DeclarationIds(types, def.members)) {
            let member = types.ReadMember(id)
            if (member.initializer != ARENA_INVALID_ID) { members[types.ReadString(member.name)] = member.initializer }
        }
        let offset = TranslatorAST.GetSuperInstanceVarSize(pool, receiver.ty)
        for (item in AstGetVarsInitializationOrderWithPositions(decl)) {
            let field = item.decl.getOrThrow()
            let initFn = members.get(field.identifier.Val()) ?? continue
            let loc = TranslateLocation(field)
            let value = emit.CreateApply(ReturnTypeOf(pool, types.ReadFunction(initFn).signature), External(initFn),
                ArenaCallContext(args: [receiver], thisType: receiver.ty), CurrentBlock())
            SetExpressionLocation(value, loc)
            let path = ArrayList<UInt64>([offset + item.fieldPosition])
            let ty = ArenaGetInstMemberTypeByPath(pool, receiver.ty, path)
            let cast = if (value.ty == ty) { value } else { TypeCastOrBoxIfNeeded(value, ty, loc) }
            SetExpressionLocation(emit.CreateStoreElementRef(cast, receiver, path.toArray(), CurrentBlock()), loc)
        }
    }

    public func Visit(funcDecl: AstFuncDecl): Option<IrVal> {
        if (funcDecl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ABSTRACT, AstAttribute.ENUM_CONSTRUCTOR) ||
            IsExternalForeign(funcDecl)) {
            return None
        }
        if (AstIsCommonWithoutDefault(funcDecl)) {
            return None
        }
        let isLifted = localConstFuncs.HasElement(funcDecl)
        if (isLifted && !IsTopLevel(funcDecl)) {
            return None
        }
        let isLocal = if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
            !AstIsGlobalOrMember(ownerFunc)
        } else {
            !AstIsGlobalOrMember(funcDecl)
        }
        if (isLocal && !isLifted && !(IsTopLevel(funcDecl) && subst.isSome() && funcDecl.isConst)) {
            if (let Some(registry) <- mono) {
                for (item in registry.catalog.FindByGenericDecl(funcDecl) where registry.IsNestedLambda(item)) {
                    if (!registry.MatchesLexicalScope(item, subst)) { continue }
                    let lowered = TranslateNestedFunc(funcDecl, item: item) ?? continue
                    if (!funcDecl.TestAttr(AstAttribute.GENERIC)) { return lowered }
                }
            }
            return TranslateNestedFunc(funcDecl)
        }
        let fn = shell
        if (let None <- funcDecl.funcBody) {
            return None
        }
        if (funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            if (let Some(funcBody) <- funcDecl.funcBody) {
                if (let None <- funcBody.body) {
                    return None
                }
            }
        }

        let body = emit.body.RootGroup()
        blockGroupStack.add(body)
        let savedAstFuncDecl = currentAstFuncDecl
        let savedDelayExitSignal = delayExitSignal
        delayExitSignal = None
        currentFunc = fn
        currentAstFuncDecl = funcDecl
        scopeOverflow = funcDecl.overflowStrategy
        let savedBlock = currentBlock
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        if (TranslatorAST.NeedCreateDebugForFirstParam(pool, fn)) {
            emit.CreateDebug(pool.GetUnitTy(), RootParam(0), "this", entry)
        }
        BindingFuncParam(funcDecl, fn, entry)
        let returnType = ReturnTypeOf(pool, types.ReadFunction(fn).signature)
        if (!IsVoid(pool, returnType)) {
            let slot = emit.CreateAllocate(pool.GetRefTy(returnType), returnType, entry)
            SetGroupReturn(body, slot)
            if (ReturnsReceiver(types, types.ReadFunction(fn))) { emit.CreateStore(RootParam(0), slot, entry) }
        }
        currentBlock = entry
        if (let Some(funcBody) <- funcDecl.funcBody) {
            if (let Some(astBody) <- funcBody.body) {
                TranslateConstructorDefaultFieldInitializers(funcDecl, funcBody)
                let lastBlock = CurrentBlock()
                let result = Translator.TranslateASTNode(astBody, this)
                if (TerminatorOf(lastBlock).isNone()) {
                    emit.CreateGoTo(GetBlockByAST(astBody), lastBlock)
                }
                if (TerminatorOf(CurrentBlock()).isNone()) {
                    EmitImplicitFunctionExit(fn, result)
                }
            } else if (TerminatorOf(CurrentBlock()).isNone()) {
                emit.CreateExit(None, CurrentBlock())
            }
        }
        EmitObjectInitReturn(fn, body)
        currentBlock = savedBlock
        delayExitSignal = savedDelayExitSignal
        currentFunc = None
        currentAstFuncDecl = savedAstFuncDecl
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return None
    }

    private func EmitObjectInitReturn(fn: FuncId, body: GroupId): Unit {
        if (!ReturnsReceiver(types, types.ReadFunction(fn))) {
            return
        }
        let owner = types.ReadFunction(fn).owner
        if (owner == ARENA_INVALID_ID || !IsObject(pool, types.ReadDefinition(owner).typeId)) { return }
        for (block in ArenaGroupBlocks(emit.body, body)) {
            if (let Some(exit) <- TerminatorOf(block)) {
                if (ArenaKind(emit.body, exit) == ExprKind.EXIT) {
                    let receiverType = ReturnTypeOf(pool, types.ReadFunction(fn).signature)
                    let receiverSlot = GroupReturn(emit.body.RootGroup()).getOrThrow()
                    let receiver = emit.InsertBefore(exit, ExprKind.LOAD, receiverType, [receiverSlot])
                    let registration = emit.InsertBefore(exit, ExprKind.INTRINSIC, receiverType, [receiver],
                        payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.REGISTER_FINALIZER))])
                    emit.InsertBefore(exit, ExprKind.STORE, pool.GetUnitTy(), [registration, receiverSlot])
                }
            }
        }
    }

    private func TranslateConstructorDefaultFieldInitializers(funcDecl: AstFuncDecl, funcBody: AstFuncBody): Unit {
        if (!AstIsInstanceConstructor(funcDecl)) {
            return
        }
        let owner = match (funcDecl.outerDecl) {
            case Some(value) => value
            case None => return
        }
        let thisVar = RootParam(0)
        SetSymbolTable(owner, thisVar)
        if (TranslatorAST.HasDelegatedThisCall(funcBody)) {
            return
        }
        if (owner.TestAnyAttr(AstAttribute.COMMON, AstAttribute.SPECIFIC)) {
            let typeDef = chirTy.GetGlobalNominalCache(owner)
            let varInitFunc = types.ReadDefinition(typeDef).initializer
            let args = ArrayList<IrVal>()
            args.add(thisVar)
            emit.CreateApply(ReturnTypeOf(pool, types.ReadFunction(varInitFunc).signature), External(varInitFunc),
                Call(args: args, thisType: thisVar.ty), CurrentBlock())
            return
        }
        if (owner.astKind != ASTKind.CLASS_DECL && owner.astKind != ASTKind.STRUCT_DECL) {
            return
        }
        var fieldOffset = TranslatorAST.GetSuperInstanceVarSize(pool, thisVar.ty)
        for (member in owner.GetMemberDeclPtrs()) {
            if (member.astKind != ASTKind.VAR_DECL || member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            let varDecl = TranslatorAST.RequireNodeAsVarDecl(member)
            if (let Some(initializer) <- varDecl.initializer) {
                let initValue = TranslateExprArg(initializer)
                let loc = TranslateLocation(member)
                let path = ArrayList<UInt64>()
                path.add(fieldOffset)
                let pureCurObjType = StripRef(pool, thisVar.ty)
                CJC_ASSERT(!IsRef(pool, pureCurObjType) && IsCustom(pool, pureCurObjType))
                let memberTy = ArenaGetInstMemberTypeByPath(pool, pureCurObjType, path)
                let storedValue = if (initValue.ty == memberTy) {
                    initValue
                } else {
                    TypeCastOrBoxIfNeeded(initValue, memberTy, loc)
                }
                let store = emit.CreateStoreElementRef(storedValue, GetCurrentThisObject(), path.toArray(), CurrentBlock())
                SetExpressionLocation(store, loc)
            }
            fieldOffset++
        }
    }

    public func Visit(mainDecl: AstMainDecl): Option<IrVal> {
        let fn = shell
        let funcBody = match (mainDecl.funcBody) {
            case Some(value) => value
            case None =>
                if (let Some(desugared) <- mainDecl.GetDesugarDecl()) {
                    match (desugared.funcBody) {
                        case Some(value) => value
                        case None => return None
                    }
                } else {
                    return None
                }
        }
        let body = emit.body.RootGroup()
        blockGroupStack.add(body)
        let savedAstFuncDecl = currentAstFuncDecl
        let savedDelayExitSignal = delayExitSignal
        delayExitSignal = None
        currentFunc = fn
        currentAstFuncDecl = None
        let savedBlock = currentBlock
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        currentBlock = entry
        if (let Some(astBody) <- funcBody.body) {
            let result = Translator.TranslateASTNode(astBody, this)
            if (TerminatorOf(entry).isNone()) {
                emit.CreateGoTo(GetBlockByAST(astBody), entry)
            }
            if (TerminatorOf(CurrentBlock()).isNone()) {
                EmitImplicitFunctionExit(fn, result)
            }
        } else if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
        currentBlock = savedBlock
        delayExitSignal = savedDelayExitSignal
        currentFunc = None
        currentAstFuncDecl = savedAstFuncDecl
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return None
    }

    public func Visit(varDecl: AstVarDecl): Option<IrVal> {
        if (currentBlock.isNone()) {
            return globalSymbolTable.TryGet(varDecl).map({ value => External(value) })
        }
        if (localConstVars.HasElement(varDecl)) {
            return None
        }
        let initializer = varDecl.initializer
        var leftValue = TranslateLeftValueOfVarDecl(varDecl, initializer.isNone(), true)
        if (let Some(initializerExpr) <- initializer) {
            let oldCompileTimeValueMark = emit.inConstFunc
            emit.inConstFunc = oldCompileTimeValueMark || varDecl.isConst
            let initNode = TranslateExprArg(initializerExpr)
            emit.inConstFunc = oldCompileTimeValueMark
            leftValue = Some(StoreRValueToLValue(varDecl, initNode, leftValue))
        }
        let finalLeftValue = leftValue ??
            throw IllegalStateException("faithful AST2CHIR VarDecl has no left value: ${varDecl.identifier.Val()}")
        SetSymbolTable(varDecl, finalLeftValue)
        return Some(finalLeftValue)
    }

    private func TranslateLeftValueOfVarDecl(decl: AstVarDecl, rValueIsEmpty: Bool, isLocalVar: Bool): Option<IrVal> {
        var leftValue: Option<IrVal> = None
        let varPos = TranslateLocation(decl)
        let leftType = TranslateType(decl)
        if (isLocalVar) {
            if (ShouldCreateAlloc(decl, opts, rValueIsEmpty)) {
                let allocate = emit.CreateAllocate(pool.GetRefTy(leftType), leftType, CurrentBlock())
                SetExpressionLocation(allocate, varPos)
                let allocatedValue = allocate
                leftValue = Some(allocatedValue)
                if (!decl.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                    SetSourceName(allocatedValue, decl.identifier.Val())
                    let debugInfo = emit.CreateDebug(pool.GetUnitTy(), allocatedValue,
                        decl.identifier.Val(), CurrentBlock())
                    SetExpressionLocation(debugInfo, varPos)
                    SetWarning(debugInfo, GetDeclLoc(types, decl))
                }
                let bits = BuildVarDeclAttr(decl).GetBits()
                AppendAttrs(allocatedValue.id, bits.GetRawAttrs(), bits.GetHiAttrs())
            }
        } else {
            let symbol = GetSymbolTable(decl)
            let bits = BuildVarDeclAttr(decl).GetBits()
                AppendAttrs(symbol.id, bits.GetRawAttrs(), bits.GetHiAttrs())
            leftValue = Some(symbol)
        }
        return leftValue
    }

    private func StoreRValueToLValue(decl: AstVarDecl, rVal: IrVal, lVal: Option<IrVal>): IrVal {
        let leftType = TranslateType(decl)
        let varPos = TranslateLocation(decl)
        if (let Some(leftValue) <- lVal) {
            CreateAndAppendWrappedStore(rVal, leftValue, varPos)
            return leftValue
        }
        let warnPos = GetDeclLoc(types, decl)
        let castedValue = TypeCastOrBoxIfNeeded(rVal, leftType, varPos)
        if (!decl.TestAttr(AstAttribute.IMPLICIT_ADD) && !decl.isConst) {
            let debugInfo = emit.CreateDebug(pool.GetUnitTy(), castedValue,
                decl.identifier.Val(), CurrentBlock())
            SetExpressionLocation(debugInfo, varPos)
            SetWarning(debugInfo, warnPos)
            AppendAttrs(debugInfo.id, ArenaAttr(Attribute.READONLY), 0)
        }
        return castedValue
    }


    // C++: TranslateBlock.cpp:39-59 CollectBlockBodyNodes.
    internal func CollectBlockBodyNodes(block: AstBlock): ArrayList<AstNode> {
        let nodes = ArrayList<AstNode>()
        for (body in block.body) {
            if (let Some(funcDecl) <- (body as AstFuncDecl)) {
                if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
                    if (let Some(lookup) <- clonesOf) {
                        TranslatorAST.CollectInstantiatedFuncNodes(nodes, funcDecl, lookup)
                    }
                    nodes.add(funcDecl)
                    continue
                }
            }
            nodes.add(body)
        }
        return nodes
    }

    public func Visit(expr: AstLambdaExpr): Option<IrVal> {
        let funcBody = expr.funcBody ??
            throw IllegalStateException("faithful AST2CHIR LambdaExpr has no FuncBody")
        let astBody = funcBody.body ??
            throw IllegalStateException("faithful AST2CHIR LambdaExpr FuncBody has no body")
        let lambdaTrans = SetupContextForLambda(astBody, subst)
        if (expr.overflowStrategy != OverflowStrategy.NA) { lambdaTrans.scopeOverflow = expr.overflowStrategy }
        let funcTy = TranslatorAST.RequireFuncType(pool, TranslateType(expr))
        let body = emit.CreateBlockGroup()
        var mangledName = LambdaIdentifier(expr)
        if (!opts.freestanding && IsCFunc(pool, funcTy)) {
            mangledName += CFFI_FUNC_SUFFIX
        }
        let lambda = emit.CreateLambda(funcTy, funcTy, body, CurrentBlock(), isLocalFunc: true,
            identifier: mangledName, srcCodeIdentifier: "$lambda")
        SetExpressionLocation(lambda, TranslateLocation(expr))
        lambdaTrans.BindLambdaParams(funcBody, lambda, funcTy)
        if (expr.TestAttr(AstAttribute.MOCK_SUPPORTED)) {
            AppendAttrs(emit.body.ReadGroup(body).value, ArenaAttr(Attribute.NO_INLINE), 0)
        }
        return lambdaTrans.TranslateLambdaBody(lambda, funcBody)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp:62-103.
    private func SetupContextForLambda(body: AstBlock, mapping: Option<TypeSubst>): Translator {
        let trans = Copy(mapping)
        let usedCapturedDecls = HashSet<AstNode>()
        AstWalker(body, localVisits: true, visitPre: { node: AstNode =>
            if (let Some(target) <- node.GetTarget()) {
                if ((target.astKind == ASTKind.VAR_DECL && target.TestAttr(AstAttribute.IS_CAPTURE)) ||
                    target.astKind == ASTKind.FUNC_DECL) {
                    usedCapturedDecls.add(target)
                }
            }
            AstVisitAction.WALK_CHILDREN
        }).Walk()
        let capturedSymbol = ArrayList<(AstNode, IrVal)>()
        for ((node, symbol) in localValSymbolTable.GetALL()) {
            if (node.astKind != ASTKind.VAR_DECL) {
                trans.SetSymbolTable(node, symbol)
                continue
            }
            let varDecl = (node as AstVarDecl).getOrThrow()
            if (!varDecl.TestAttr(AstAttribute.IS_CAPTURE) || varDecl.isVar) {
                trans.SetSymbolTable(node, symbol)
                continue
            }
            if (!usedCapturedDecls.contains(node)) {
                continue
            }
            capturedSymbol.add((node, symbol))
        }
        sort(capturedSymbol, by: { left: (AstNode, IrVal), right: (AstNode, IrVal) =>
            if (AstCompNodeByPos(left[0], right[0])) {
                Ordering.LT
            } else if (AstCompNodeByPos(right[0], left[0])) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: false)
        for ((node, symbol) in capturedSymbol) {
            trans.SetSymbolTable(node, GetDerefedValue(symbol))
        }
        for (blockGroup in blockGroupStack) {
            trans.blockGroupStack.add(blockGroup)
        }
        trans.currentBlock = currentBlock
        trans.currentFunc = currentFunc
        trans.currentAstFuncDecl = currentAstFuncDecl
        for ((nodeId, value) in exprValueTable) {
            trans.exprValueTable[nodeId] = value
        }
        return trans
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp:105-124.
    private func TranslateLambdaBody(lambda: IrVal, funcBody: AstFuncBody,
        hasInitial!: Bool = false): Option<IrVal> {
        let body = emit.body.LambdaGroup(emit.DefExpr(lambda))
        blockGroupStack.add(body)
        currentLambda = lambda
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        currentBlock = entry
        CreateLambdaParamDebugs(funcBody, lambda, entry, hasInitial: hasInitial)
        let retType = ReturnTypeOf(pool, lambda.ty)
        let retSlot = emit.CreateAllocate(pool.GetRefTy(retType), retType, entry)
        SetGroupReturn(body, retSlot)
        let astBody = funcBody.body.getOrThrow()
        let result = Translator.TranslateASTNode(astBody, this)
        if (TerminatorOf(entry).isNone()) {
            emit.CreateGoTo(GetBlockByAST(astBody), entry)
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            EmitImplicitLambdaExit(lambda, result)
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return lambda
    }

    public func Visit(decl: AstVarWithPatternDecl): Option<IrVal> {
        if (currentBlock.isNone()) {
            return globalSymbolTable.TryGet(decl).map({ symbol => External(symbol) })
        }
        if (localConstVars.HasElement(decl)) {
            return None
        }
        let initValue: Option<IrVal> = if (let Some(initializer) <- decl.initializer) {
            let value = TranslateExprArg(initializer)
            SetValueAnnotation(value.id, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
            Some(value)
            } else {
                None
            }
        FlattenVarWithPatternDecl(TranslatorAST.RequirePattern(decl.irrefutablePattern, "var-with-pattern pattern"), initValue)
        return None
    }

    private func TranslateNestedFunc(funcDecl: AstFuncDecl, item!: Option<MonoItem> = None): Option<IrVal> {
        if (funcDecl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ABSTRACT) || IsExternalForeign(funcDecl)) {
            return None
        }
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful AST2CHIR nested FuncDecl has no FuncBody")
        let astBody = funcBody.body ??
            throw IllegalStateException("faithful AST2CHIR nested FuncDecl has no body")
        let lambdaTrans = SetupContextForLambda(astBody, item.map({ found => found.subst }) ?? subst)
        if (funcDecl.overflowStrategy != OverflowStrategy.NA) { lambdaTrans.scopeOverflow = funcDecl.overflowStrategy }
        let funcTy = TranslatorAST.RequireFuncType(pool, lambdaTrans.TranslateType(FunctionSignatureNode(funcDecl)))
        let body = emit.CreateBlockGroup()
        let genericTys = ArrayList<ChirTypeId>()
        if (let Some(generic) <- funcBody.generic) {
            if (item.isNone() && funcDecl.TestAttr(AstAttribute.GENERIC)) {
                for (typeParam in generic.typeParameters) {
                    genericTys.add(TranslateType(typeParam))
                }
            }
        }
        let identifier = if (let Some(concrete) <- item) { concrete.mangledName }
            else if (subst.isSome()) { ArenaSymbolName(types, types.ReadFunction(CurrentFunction()).name) + "$local$" + funcDecl.mangledName }
            else if (funcDecl.mangledName.isEmpty()) {
            ArenaSymbolName(types, types.ReadFunction(CurrentFunction()).name) + "$local$" + funcDecl.identifier.Val()
        } else {
            funcDecl.mangledName
        }
        let lambda = emit.CreateLambda(funcTy, funcTy, body, CurrentBlock(), isLocalFunc: true,
            identifier: identifier, srcCodeIdentifier: funcDecl.identifier.Val(), generics: Array<ChirTypeId>(genericTys.size, { i => genericTys[i] }))
        SetExpressionLocation(lambda, TranslateLocation(funcDecl))
        if (!genericTys.isEmpty()) { state.localGenerics[emit.DefExpr(lambda)] = genericTys }
        if (HasLocalModifier(funcDecl, AstTokenKind.EXCLAVE)) {
            EnableExprAttr(emit.DefExpr(lambda), Attribute.EXCLAVE)
        }
        if (funcDecl.isConst) {
            SetPayloadWord(lambda, 3, emit.body.WordAt(emit.body.Payload(emit.DefExpr(lambda)), 3) | 2u64)
        }
        let lambdaValue = lambda
        // The template owns the declaration binding for local generic functions.
        if (item.isNone() || !funcDecl.TestAttr(AstAttribute.GENERIC)) {
            localValSymbolTable.Set(funcDecl, lambdaValue)
        }
        if (let Some(concrete) <- item) { state.localInstances[concrete.mangledName] = lambdaValue }
        if (item.isNone() && (let Some(registry) <- mono)) {
            for (specialized in registry.catalog.FindByGenericDecl(funcDecl) where registry.MatchesLexicalScope(specialized, subst)) {
                if (let Some(value) <- state.localInstances.get(specialized.mangledName)) {
                    SetPayloadWord(value, 6, UInt64(emit.DefExpr(lambda)))
                }
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC) && (let Some(lookup) <- clonesOf)) {
            for (inst in lookup(funcDecl)) {
                let expr = GetSymbolTable(inst)
                SetPayloadWord(expr, 6, UInt64(emit.DefExpr(lambda)))
            }
        }
        lambdaTrans.BindLambdaParams(funcBody, lambda, funcTy)
        let hostParams = funcBody.paramLists[0].params
        for (i in 0..hostParams.size) {
            let param = hostParams[i]
            if (let Some(desugarDecl) <- param.desugarDecl) {
                // C++ Translator::TranslateNestedFunc recursively translates a local function's default-parameter
                // functions and records their host lambda (TranslateFuncDecl.cpp:505-514).
                let helperItem = item.flatMap({ host => mono.getOrThrow().catalog.DefaultHelper(host, desugarDecl) })
                let defaultArgFunc = TranslateNestedFunc(desugarDecl, item: helperItem).getOrThrow()
                let host = Param(lambda, i)
                SetPayloadWord(defaultArgFunc, 5, UInt64(host.id))
                emit.body.SetParameterDefaultValue(host.id, defaultArgFunc.id)
                lambdaTrans.SetSymbolTable(desugarDecl, defaultArgFunc)
            }
        }
        lambdaTrans.SetSymbolTable(funcDecl, lambdaValue)
        return lambdaTrans.TranslateLambdaBody(lambda, funcBody,
            hasInitial: funcDecl.TestAttr(AstAttribute.HAS_INITIAL))
    }

    private func BindingFuncParam(funcDecl: AstFuncDecl, fn: FuncId, entry: BlockId): Unit {
        let body = funcDecl.funcBody.getOrThrow()
        let params = body.paramLists[0].params
        let offset: Int64 = if (params.size < Int64(types.ReadFunction(fn).defaultHelpers.len)) { 1 } else { 0 }
        CJC_ASSERT(params.size + offset == Int64(types.ReadFunction(fn).defaultHelpers.len))
        var idx: Int64 = 0
        for (param in params) {
            let value = RootParam(idx + offset)
            localValSymbolTable.Set(param, value)
            let debugInfo = emit.CreateDebug(pool.GetUnitTy(), value,
                param.identifier.GetRawText(), entry)
            SetExpressionLocation(debugInfo, TranslateLocationWithoutScope(types, param.begin, param.end))
            SetWarning(debugInfo, GetDeclLoc(types, param))
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
                SetSkipCheck(debugInfo, SkipKind.SKIP_DCE_WARNING)
            }
            idx++
        }
    }

    private func BindLambdaParams(funcBody: AstFuncBody, lambda: IrVal, funcTy: ChirTypeId): Unit {
        if (funcBody.paramLists.isEmpty()) {
            return
        }
        let params = funcBody.paramLists[0].params
        let paramTys = ArrayList<ChirTypeId>(ParamTypesOf(pool, funcTy))
        var idx: Int64 = 0
        for (param in params) {
            if (idx < paramTys.size) {
                let chirParam = emit.CreateParameter(paramTys[idx],
                    TranslateLocationWithoutScope(types, param.begin, param.end), lambda)
                SetSourceName(chirParam, param.identifier.GetRawText())
                localValSymbolTable.Set(param, chirParam)
            }
            idx++
        }
    }

    private func CreateLambdaParamDebugs(funcBody: AstFuncBody, lambda: IrVal, entry: BlockId,
        hasInitial!: Bool = false): Unit {
        if (funcBody.paramLists.isEmpty()) {
            return
        }
        let params = funcBody.paramLists[0].params
        let offset: Int64 = if (params.size < Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len)) { 1 } else { 0 }
        CJC_ASSERT(params.size + offset == Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len))
        var idx: Int64 = 0
        for (param in params) {
            let debugInfo = emit.CreateDebug(pool.GetUnitTy(), Param(lambda, idx + offset),
                param.identifier.GetRawText(), entry)
            SetExpressionLocation(debugInfo, TranslateLocationWithoutScope(types, param.begin, param.end))
            SetWarning(debugInfo, GetDeclLoc(types, param))
            if (hasInitial) {
                SetSkipCheck(debugInfo, SkipKind.SKIP_DCE_WARNING)
            }
            idx++
        }
    }

    private func LambdaIdentifier(expr: AstLambdaExpr): String {
        if (subst.isSome()) {
            let ordinal = state.nextLambda
            state.nextLambda++
            return ArenaSymbolName(types, types.ReadFunction(CurrentFunction()).name) + "$lambda$" + ordinal.toString()
        }
        if (!expr.mangledName.isEmpty()) {
            return expr.mangledName
        }
        let owner = ArenaSymbolName(types, types.ReadFunction(CurrentFunction()).name)
        let id = lambdaCounter
        lambdaCounter++
        return owner + "$lambda$" + id.toString()
    }

    private func FlattenVarWithPatternDecl(pattern: AstPattern, initValue: Option<IrVal>,
        isLocalPattern!: Bool = true): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            HandleVarWithVarPattern(varPattern, initValue, isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            HandleTupleOrEnumPatternDecl(tuplePattern, tuplePattern.patterns, initValue,
                isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            HandleTupleOrEnumPatternDecl(enumPattern, enumPattern.patterns, initValue, isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            return
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func HandleVarWithVarPattern(pattern: AstVarPattern, initValue: Option<IrVal>,
        isLocalPattern!: Bool = true): Unit {
        let varDecl = pattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
        var leftValue = TranslateLeftValueOfVarDecl(varDecl, initValue.isNone(), isLocalPattern)
        if (let Some(value) <- initValue) {
            let storedValue = StoreRValueToLValue(varDecl, value, leftValue)
            leftValue = Some(storedValue)
        }
        SetSymbolTable(varDecl, leftValue ??
            throw IllegalStateException("faithful AST2CHIR var pattern has no left value"))
    }

    internal func HandleTupleOrEnumPatternDecl(pattern: AstPattern, subPatterns: ArrayList<AstPattern>,
        initValue: Option<IrVal>, isLocalPattern!: Bool = true): Unit {
        let isEnumPattern = pattern.astKind == ASTKind.ENUM_PATTERN
        var leftValue: Option<IrVal> = None
        if (let Some(value) <- initValue) {
            leftValue = Some(CastValueIfNeeded(GetDerefedValue(value), TranslateType(pattern)))
        }
        var idx: Int64 = 0
        for (subPattern in subPatterns) {
            var fieldValue: Option<IrVal> = None
            if (let Some(value) <- leftValue) {
                let baseValue = if (isEnumPattern) {
                    let enumPattern = (pattern as AstEnumPattern) ??
                        throw IllegalStateException("faithful AST2CHIR enum pattern has wrong AST kind")
                    CastEnumValueToConstructorTupleType(value, enumPattern)
                } else {
                    value
                }
                let path = ArrayList<UInt64>()
                path.add(UInt64(if (isEnumPattern) { idx + 1 } else { idx }))
                fieldValue = emit.CreateField(TranslateType(subPattern),
                    GetDerefedValue(baseValue), path.toArray(), CurrentBlock())
            }
            FlattenVarWithPatternDecl(subPattern, fieldValue, isLocalPattern: isLocalPattern)
            idx++
        }
    }
}
