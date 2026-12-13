package cjcj::chir.translate

@When[test]
import cjcj::chir.*
@When[test]
import std.collection.*
@When[test]
import cjcj::ast.{
    Attribute as AstAttr, Block as AstBlock, CallExpr, CallKind, ClassBody, ClassDecl, CreateBinaryExpr, CreateBlock,
    CreateCallExpr, CreateFuncArg, CreateFuncBody, CreateFuncDecl, CreateFuncParam, CreateFuncParamList,
    CreateIfExpr, CreateLitConstExpr, CreateRefExpr, CreateTupleLit, Decl, Expr, File as AstFile, FuncArg, FuncDecl, FuncParam,
    FuncParamList, FuncTy, Generic, GenericParamDecl, GenericsTy, LitConstKind, MemberAccess, MonoCatalog,
    Node, Package as AstPackage, Position as AstPosition, PrimitiveTy, RefExpr, SrcIdentifier, StructBody, StructDecl,
    TokenKind, Ty, TypeKind as AstTypeKind, VarDecl, VisitAction, Walker
}
@When[test]
import cjcj::basic.{DiagnosticEngine, SourceManager, Linkage as BasicLinkage}
@When[test]
import cjcj::incremental_compilation.IncreKind
@When[test]
import cjcj::mangle.CHIRMangler
@When[test]
import cjcj::option.{GlobalOptions, OptimizationLevel}
@When[test]
import cjcj::sema.TypeManager
@When[test]
import cjcj::sema.GenericInstantiation.{CollectPackageMonoItems, InstantiationPolicy}

@When[test]
protected class ArenaASTFixture {
    protected let options = GlobalOptions()
    protected let ast = AstPackage("arena_payload")
    protected let file = AstFile()
    protected let intTy = PrimitiveTy(AstTypeKind.TYPE_INT64)
    protected let boolTy = PrimitiveTy(AstTypeKind.TYPE_BOOLEAN)
    protected let unitTy = PrimitiveTy(AstTypeKind.TYPE_UNIT)
    protected let sources = SourceManager()

    protected init() {
        file.fileName = "body.cj"
        file.filePath = file.fileName
        let id = sources.AddSource(file.filePath, "", packageName: Some(ast.fullPackageName))
        file.begin = AstPosition(id, 1, 1)
        file.end = file.begin
        file.curPackage = ast
        ast.files.add(file)
    }

    protected func Integer(n: Int64): Expr { CreateLitConstExpr(LitConstKind.INTEGER, n.toString(), intTy) }
    protected func Boolean(flag: Bool): Expr { CreateLitConstExpr(LitConstKind.BOOL, if (flag) { "true" } else { "false" }, boolTy) }

    protected func Block(nodes: Array<Node>, ty: Ty): AstBlock {
        return CreateBlock(ArrayList<Node>(nodes), Some(ty))
    }

    protected func Add(name: String, nodes: Array<Node>, result: Ty, params!: Array<FuncParam> = []): FuncDecl {
        let sig = FuncTy(Array<Ty>(params.size, { i => params[i].GetTy().getOrThrow() }), result)
        let astBody = Block(nodes, result)
        let list = CreateFuncParamList(ArrayList<FuncParam>(params), None)
        let body = CreateFuncBody(ArrayList<FuncParamList>([list]), None, Some(astBody), Some(sig))
        let fn = CreateFuncDecl(name, Some(body), None)
        Publish(fn, name)
        return fn
    }

    protected func Publish(decl: Decl, name: String): Unit {
        decl.curFile = file
        decl.fullPackageName = ast.fullPackageName
        decl.mangledName = name
        decl.toBeCompiled = true
        decl.rawMangleName = name
        decl.EnableAttr(AstAttr.GLOBAL)
        file.decls.add(decl)
    }

    protected func Binary(kind: TokenKind, lhs: Expr, rhs: Expr, ty!: Option<Ty> = None): Expr {
        let expr = CreateBinaryExpr(lhs, rhs, kind)
        expr.SetTy(ty ?? intTy)
        return expr
    }

    protected func Parameter(name: String, ty: Ty): FuncParam {
        return CreateFuncParam(name, None, None, Some(ty))
    }

    protected func Call(fn: FuncDecl, result: Ty, args: Array<Expr>): Expr {
        let values = ArrayList<FuncArg>()
        let typedArgs = ArrayList<Option<FuncArg>>()
        for (expr in args) {
            let arg = CreateFuncArg(expr)
            values.add(arg)
            typedArgs.add(Some(arg))
        }
        let call = CreateCallExpr(CreateRefExpr(fn), values, Some(fn), Some(result), CallKind.CALL_DECLARED_FUNCTION)
        call.desugarArgs = Some(typedArgs)
        return call
    }

    protected func Lowerer(): ArenaAST2CHIR {
        return ArenaAST2CHIR(sources, chirWFC: true, opts: options,
            clonedDecls: ast.genericInstantiatedDecls)
    }

    protected func Build(workers!: Int64 = 1): (ArenaAST2CHIRBuildResult, ASTDeclarations, ASTDeclarations) {
        let result = Lowerer().BuildArenaPackageWithStats(ast, workers: workers)
        for (body in result.arena.ToWirePackage().functions) { body.Freeze(verify: true) }
        let decls = ASTDeclarations(result.arena)
        return (result, decls, decls)
    }

    protected func Arena(workers!: Int64 = 1): (ChirArenaPackage, ASTDeclarations, ASTDeclarations) {
        let (result, decls, allocations) = Build(workers: workers)
        return (result.arena, decls, allocations)
    }

    protected func IncrementalArena(): ChirArenaPackage {
        let lower = ArenaAST2CHIR(sources,
            diag: Some(DiagnosticEngine()), kind: IncreKind.INCR, chirWFC: true)
        return lower.BuildArenaPackage(ast)
    }
}

@When[test]
protected func ArenaASTBody(pkg: ChirArenaPackage, name: String): ChirFuncArena {
    let types = pkg.typeArena
    for (i in 0..types.FunctionCount()) {
        if (types.ReadString(types.ReadFunction(i).name) == GLOBAL_VALUE_PREFIX + name) {
            return pkg.GetBody(i).getOrThrow()
        }
    }
    throw IllegalStateException("missing function " + name)
}

@When[test]
protected func ArenaASTShape(body: ChirFuncArena): ArrayList<ArrayList<Int64>> {
    body.Freeze(verify: true)
    let fingerprint = ArrayList<ArrayList<Int64>>()
    for (i in 0..body.BlockCount()) {
        let block = body.ReadBlock(i)
        let entries = ArrayList<Int64>([Int64(block.exprCount), Int64(block.predLen)])
        var expr = block.firstExpr
        while (expr != ARENA_INVALID_ID) {
            let row = body.ReadExpr(expr)
            entries.add(Int64(row.kind))
            entries.add(if (row.result == ARENA_INVALID_ID) { -1 } else {
                Int64(body.Types().ReadType(body.ReadValue(row.result).typeId).kind)
            })
            for (j in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                entries.add(Int64(body.ReadValue(body.Operand(expr, j)).meta))
            }
            expr = body.ReadLink(expr).next
        }
        fingerprint.add(entries)
    }
    return fingerprint
}

@When[test]
protected class MonoFixture {
    protected let f = ArenaASTFixture()
    let tm = TypeManager()
    let opts: GlobalOptions
    let mangler = CHIRMangler(false)

    protected init() { opts = f.options; opts.optimizationLevel = OptimizationLevel.O2 }

    func Formal(name: String): GenericsTy {
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier(name)
        param.mangledName = name
        let ty = tm.GetGenericsTy(param)
        param.SetTy(ty)
        return ty
    }

    func GenericDecl(decl: Decl, params: Array<GenericsTy>): Unit {
        let generic = Generic()
        for (p in params) {
            let param = p.decl.getOrThrow()
            param.outerDecl = decl
            generic.typeParameters.add(param)
        }
        decl.EnableAttr(AstAttr.GENERIC)
        if (let Some(fn) <- (decl as FuncDecl)) { fn.funcBody.getOrThrow().generic = generic }
        else { decl.generic = generic }
    }

    func Call(fn: FuncDecl, args: Array<Expr>, types: Array<Ty>, ret: Ty): CallExpr {
        let call = (f.Call(fn, ret, args) as CallExpr).getOrThrow()
        let ref = (call.baseFunc.getOrThrow() as RefExpr).getOrThrow()
        ref.SetTy(tm.GetFunctionTy(Array<Ty>(args.size, { i => args[i].GetTy().getOrThrow() }), ret))
        ref.instTys.add(all: types)
        return call
    }

    protected func Functions(): Unit {
        let t = Formal("T")
        let x = f.Parameter("x", t)
        let local = VarDecl()
        local.identifier = SrcIdentifier("temp")
        local.SetTy(t)
        local.initializer = CreateRefExpr(x)
        let id = f.Add("id", [local, CreateRefExpr(local)], t, params: [x])
        GenericDecl(id, [t])

        let u = Formal("U")
        let y = f.Parameter("y", u)
        let forward = f.Add("forward", [Call(id, [CreateRefExpr(y)], [u], u)], u, params: [y])
        GenericDecl(forward, [u])
        let condition = Call(forward, [f.Boolean(true)], [f.boolTy], f.boolTy)
        let value = Call(forward, [f.Integer(42)], [f.intTy], f.intTy)
        f.Add("answer", [CreateIfExpr(condition, f.Block([value], f.intTy),
            Some(f.Block([f.Integer(0)], f.intTy)), Some(f.intTy))], f.intTy)

        let a = Formal("A")
        let b = Formal("B")
        let lhs = f.Parameter("lhs", a)
        let rhs = f.Parameter("rhs", b)
        let pairTy = tm.GetTupleTy([a, b])
        let pair = f.Add("pair", [CreateTupleLit(ArrayList<Expr>([CreateRefExpr(lhs), CreateRefExpr(rhs)]),
            pairTy)], pairTy, params: [lhs, rhs])
        GenericDecl(pair, [a, b])
        let concrete = tm.GetTupleTy([f.intTy, f.boolTy])
        f.Add("tuple_result", [Call(pair, [f.Integer(17), f.Boolean(false)], [f.intTy, f.boolTy], concrete)], concrete)

        // This call rebuilds a composite type argument in the caller's TypeManager.
        let v = Formal("V")
        let elem = f.Parameter("elem", v)
        let tuple = tm.GetTupleTy([v, f.boolTy])
        let make = CreateTupleLit(ArrayList<Expr>([CreateRefExpr(elem), f.Boolean(true)]), tuple)
        let wrap = f.Add("wrap", [Call(id, [make], [tuple], tuple)], tuple, params: [elem])
        GenericDecl(wrap, [v])
        f.Add("wrapped", [Call(wrap, [f.Integer(9)], [f.intTy], concrete)], concrete)
    }

    protected func Methods(isClass: Bool): Unit {
        let t = Formal("T")
        let owner: Decl
        let general: Ty
        let concrete: Ty
        let members: ArrayList<Decl>
        let name = if (isClass) { "Holder" } else { "Record" }
        if (isClass) {
            let cls = ClassDecl()
            cls.identifier = SrcIdentifier(name)
            cls.body = ClassBody()
            owner = cls
            general = tm.GetClassTy(cls, [t])
            concrete = tm.GetClassTy(cls, [f.intTy])
            members = cls.body.getOrThrow().decls
        } else {
            let record = StructDecl()
            record.identifier = SrcIdentifier(name)
            record.body = StructBody()
            owner = record
            general = tm.GetStructTy(record, [t])
            concrete = tm.GetStructTy(record, [f.intTy])
            members = record.body.getOrThrow().decls
        }
        owner.SetTy(general)
        GenericDecl(owner, [t])
        f.Publish(owner, name)
        let ctor = f.Add("init" + name, [], f.unitTy)
        f.file.decls.remove(at: f.file.decls.size - 1)
        ctor.outerDecl = owner
        ctor.DisableAttr(AstAttr.GLOBAL)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        if (let Some(cls) <- (owner as ClassDecl)) {
            ctor.EnableAttr(AstAttr.IN_CLASSLIKE)
            ctor.funcBody.getOrThrow().parentClassLike = cls
        } else {
            ctor.EnableAttr(AstAttr.IN_STRUCT)
            ctor.funcBody.getOrThrow().parentStruct = (owner as StructDecl)
        }
        members.add(ctor)
        let u = Formal("U")
        let x = f.Parameter("x", t)
        let y = f.Parameter("y", u)
        let method = f.Add("select" + name, [CreateRefExpr(x)], t, params: [x, y])
        f.file.decls.remove(at: f.file.decls.size - 1)
        method.DisableAttr(AstAttr.GLOBAL)
        method.EnableAttr(if (isClass) { AstAttr.IN_CLASSLIKE } else { AstAttr.IN_STRUCT })
        method.outerDecl = owner
        members.add(method)
        GenericDecl(method, [u])
        let obj = f.Parameter("obj", concrete)
        let member = MemberAccess()
        member.field = method.identifier
        member.baseExpr = CreateRefExpr(obj)
        member.target = method
        member.matchedParentTy = concrete
        member.instTys.add(f.boolTy)
        member.SetTy(tm.GetFunctionTy([f.intTy, f.boolTy], f.intTy))
        let call = (f.Call(method, f.intTy, [f.Integer(31), f.Boolean(true)]) as CallExpr).getOrThrow()
        call.baseFunc = member
        member.callOrPattern = call
        let caller = f.Add("call" + name, [call], f.intTy, params: [obj])
        let make = (f.Call(ctor, concrete, []) as CallExpr).getOrThrow()
        make.callKind = if (isClass) { CallKind.CALL_OBJECT_CREATION } else { CallKind.CALL_STRUCT_CREATION }
        make.baseFunc.getOrThrow().SetTy(tm.GetFunctionTy([], concrete))
        f.Add("run" + name, [f.Call(caller, f.intTy, [make])], f.intTy)
    }

    protected func Prepare(): Unit {
        Walker(f.file, localVisits: true, visitPre: { node: Node =>
            node.curFile = f.file
            VisitAction.WALK_CHILDREN
        }).Walk()
        mangler.CollectLocalDecls(mangler.PrepareContextForPackage(f.ast), f.ast)
    }

    protected func Collect(): MonoCatalog {
        return CollectPackageMonoItems(f.ast, tm, mangler, policy: InstantiationPolicy(opts))
    }

}

@When[test]
protected func MonoCalls(body: ChirFuncArena, name: String): Bool {
    for (i in 0..body.ValueCount()) {
        let slot = body.ReadValue(body.ValueIdAt(i))
        if (ArenaValueTag(body.ValueIdAt(i)) == ARENA_FUNCTION && body.Types().ReadString(body.Types().ReadFunction(slot.meta).name) ==
            GLOBAL_VALUE_PREFIX + name) { return true }
    }
    return false
}

@When[test]
protected class TranslationFixture {
    let pkg: ChirArenaPackage
    let types: ChirTypeArena

    init(name: String) {
        types = ChirTypeArena()
        pkg = ChirArenaPackage(types, name: name)
    }

    init(arena: ChirArenaPackage) {
        pkg = arena
        types = arena.typeArena
    }

    func Nominal(kind: CustomDefKind, name: String, params!: Array<ChirTypeId> = [], attrs!: UInt64 = 0): DefId {
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(kind))
        let prefix = if (kind == CustomDefKind.TYPE_EXTEND) { "@" } else { "_" }
        row.name = types.InternString(prefix + name)
        row.sourceName = types.InternString(name)
        row.packageName = types.InternString(pkg.name)
        row.genericParams = types.StoreDeclarationIds(params)
        row.attrBits = attrs
        let id = types.ReserveDefinition(row)
        if (kind == CustomDefKind.TYPE_EXTEND) {
            row.extendedType = types.GetInt64Ty()
            row.typeId = row.extendedType
        } else if (kind == CustomDefKind.TYPE_STRUCT) {
            row.typeId = types.GetStructTy(id, params)
        } else {
            row.typeId = types.GetClassTy(id, params)
        }
        types.SetDefinition(id, row)
        pkg.AddDefinition(id)
        return id
    }

    func Declare(name: String, signature: ChirTypeId, source!: String = "", owner!: DefId = ARENA_INVALID_ID,
        attrs!: UInt64 = 0, generics!: Array<ChirTypeId> = []): FuncId {
        var row = FuncSlot()
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + name)
        row.sourceName = types.InternString(source)
        row.packageName = types.InternString(pkg.name)
        row.signature = signature
        row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        row.owner = owner
        row.attrBits = attrs
        row.genericParams = types.StoreDeclarationIds(generics)
        let id = types.AddFunction(row)
        if (owner != ARENA_INVALID_ID) { types.AddDefMethod(owner, id) }
        return id
    }

    func Reader(owner: DefId, name: String, source: String, isStatic!: Bool = false): FuncId {
        let int = types.GetInt64Ty()
        let args = if (isStatic) { [int] } else { [types.ReadDefinition(owner).typeId, int] }
        return Declare(name, types.GetFuncTy(args, int), source: source, owner: owner,
            attrs: if (isStatic) { ArenaAttr(Attribute.STATIC) } else { 0 })
    }

    func Global(name: String, owner!: DefId = ARENA_INVALID_ID): GlobalId {
        var row = GlobalSlot()
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + name)
        row.typeId = types.GetRefTy(types.GetInt64Ty())
        row.packageName = types.InternString(pkg.name)
        row.owner = owner
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        if (owner != ARENA_INVALID_ID) {
            var def = types.ReadDefinition(owner)
            def.staticMembers = types.StoreDeclarationIds([id])
            types.SetDefinition(owner, def)
        }
        return id
    }

    func Emit(id: FuncId, build: (ArenaBodyBuilder, GroupId, BlockId) -> Unit): Unit {
        var row = types.ReadFunction(id)
        row.defined = true
        types.SetFunction(id, row)
        let body = ChirFuncArena(types, functionId: id)
        let emit = ArenaBodyBuilder(body, types, ArenaLocalInternPool(types))
        let root = emit.CreateBlockGroup()
        let entry = emit.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        build(emit, root, entry)
        body.PatchProvisionalIds(emit.pool.CommitTo(types))
        ChirArenaVerifier.Verify(body)
        pkg.AddFunctionBody(id, body)
    }
}

// Read the published directory for callers that inspect declarations after lowering.
@When[test]
protected struct ASTFunctionDecl {
    let pkg: ChirArenaPackage
    let id: FuncId

    init(pkg: ChirArenaPackage, id: FuncId) { this.pkg = pkg; this.id = id }

    protected prop hasPendingBody: Bool { get() { pkg.typeArena.ReadFunction(id).defined && !pkg.HasBody(id) } }
    protected func GetIdentifierWithoutPrefix(): String { ArenaSymbolName(pkg.typeArena, pkg.typeArena.ReadFunction(id).name) }
    protected func GetLinkTypeInfo(): BasicLinkage { pkg.FunctionLinkTypeInfo(id) }
}

@When[test]
protected struct ASTGlobalDecl {
    let pkg: ChirArenaPackage
    let row: GlobalSlot

    init(pkg: ChirArenaPackage, id: GlobalId) { this.pkg = pkg; row = pkg.typeArena.ReadGlobal(id) }

    protected func GetSrcCodeIdentifier(): String { pkg.typeArena.ReadString(row.sourceName) }
    protected func TestAttr(attr: Attribute): Bool { ArenaHasAttr((row.attrBits, row.attrHigh), attr) }
    protected func GetInitFunc(): Option<ASTFunctionDecl> {
        if (row.initializerKind == 2) { Some(ASTFunctionDecl(pkg, row.initializer)) } else { None }
    }
}

@When[test]
protected class ASTDeclarations {
    let pkg: ChirArenaPackage

    init(pkg: ChirArenaPackage) { this.pkg = pkg }

    protected func GetGlobalFunctionsRef(): Array<ASTFunctionDecl> {
        Array<ASTFunctionDecl>(Int64(pkg.FunctionCount()), { i => ASTFunctionDecl(pkg, UInt32(i)) })
    }

    protected func GetGlobalFunctions(): ArrayList<ASTFunctionDecl> {
        ArrayList<ASTFunctionDecl>(GetGlobalFunctionsRef())
    }

    protected func GetGlobalVarsRef(): Array<ASTGlobalDecl> {
        pkg.globals.toArray().map({ id => ASTGlobalDecl(pkg, id) })
    }

    // Only references without a declaration slot would require allocation
    // outside the arena. Check every published body, including nested groups.
    protected func GetAllocatedValues(): ArrayList<Any> {
        let unbound = ArrayList<Any>()
        for (body in pkg.ToWirePackage().functions) {
            for (i in 0..body.ValueCount()) {
                let id = body.ValueIdAt(i)
                let tag = ArenaValueTag(id)
                if ((tag == ARENA_FUNCTION && body.ReadValue(id).meta >= pkg.FunctionCount()) ||
                    (tag == ARENA_GLOBAL && body.ReadValue(id).meta >= pkg.typeArena.GlobalCount())) {
                    unbound.add(body.ReadValue(id))
                }
            }
        }
        return unbound
    }
}
