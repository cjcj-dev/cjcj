package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.*
import cjcj::basic.Position
import std.collection.*

private let scalarFields = ["Int8","UInt8","Byte","Int16","UInt16","Int32","UInt32","Int64","UInt64","Bool","Float32","Float64"]

func copiedValue(t: String): Bool {
    if (["String","Array<Byte>","Array<UInt8>"].contains(t)) { return true }
    if (!t.startsWith("Option<") || !t.endsWith(">")) { return false }
    let inner = jsInner(t)
    return scalarFields.contains(inner) || copiedValue(inner)
}

// Helpers are called from scopes containing source parameters. Keep their names
// in the same compiler-only namespace as the transport adapters.
private func helperName(prefix: String, t: String): String {
    return "$wasm_" + prefix + "_" + t.replace("<", "_").replace(">", "_")
}

private func rawType(): Type {
    return CreateRefType("CPointer", ArrayList<Type>([PrimitiveType("UInt8")]))
}

private func conversion(name: String, arg: Expr): Expr {
    return CreateCallExpr(CreateRefExpr(name), ArrayList<FuncArg>([CreateFuncArg(arg)]))
}

// Transport adapters are synthesized before type checking. Match the Option/Array
// names Resolve will see without replacing the user's signature or alias nodes.
private class JsTransportTypes {
    let aliases = HashMap<String, TypeAliasDecl>()
    private let expanding = HashSet<String>()

    func name(t: Type, substitutions!: HashMap<String, String> = HashMap<String, String>()): String {
        if (let Some(paren) <- (t as ParenType) && let Some(inner) <- paren.innerType) {
            return name(inner, substitutions: substitutions)
        }
        if (let Some(opt) <- (t as OptionType) && let Some(inner) <- opt.componentType) {
            var item = name(inner, substitutions: substitutions)
            let depth = if (opt.questNum > 0) { Int64(opt.questNum) } else { opt.questVector.size }
            for (_ in 0..depth) { item = "Option<" + item + ">" }
            return item
        }
        let ref = (t as RefType) ?? return t.ToString()
        let id = ref.ref.identifier.Val()
        if (!ref.HasNonEmptyTypeArguments() && let Some(actual) <- substitutions.get(id)) { return actual }
        if ((id == "Option" || id == "Array") && ref.typeArguments.size == 1 && !aliases.contains(id)) {
            return id + "<" + name(ref.typeArguments[0], substitutions: substitutions) + ">"
        }
        let decl = aliases.get(id) ?? return t.ToString()
        let body = decl.typeNode ?? return id
        let params = decl.generic.map { g => g.typeParameters } ?? ArrayList<GenericParamDecl>()
        // Leave cyclic/bad aliases to the normal type checker.
        if (params.size != ref.typeArguments.size || expanding.contains(id)) { return t.ToString() }
        let args = HashMap<String, String>()
        for (i in 0..params.size) {
            args[params[i].identifier.Val()] = name(ref.typeArguments[i], substitutions: substitutions)
        }
        expanding.add(id)
        try { return name(body, substitutions: args) } finally { expanding.remove(id) }
    }
}

// Raw descriptors belong to the adapter or to malloc. Always copy their
// contents before returning to managed code or permitting a GC safepoint.
class JsValueBridges {
    let adapters = HashMap<FuncDecl, FuncDecl>()
    let handleHooks = HashMap<Decl,(String,String)>()
    private let guestHandles = HashMap<String,(String,String)>()
    private let records = HashSet<String>()
    private let foreignHandles = HashMap<String,String>()
    let rawImports = HashSet<Decl>()
    let releases = ArrayList<FuncDecl>()

    func prepare(pkg: Package, bridges: HashSet<Int64>): Unit {
        let types = JsTransportTypes()
        guestHandles.clear()
        foreignHandles.clear()
        records.clear()
        for (file in pkg.files) {
            for (d in file.decls) {
                let n = d.identifier.Val()
                if (let Some(alias) <- (d as TypeAliasDecl)) { types.aliases[n] = alias }
                if (d.TestAttr(Attribute.JS_EXPORT) && (d is ClassDecl || d is StructDecl)) {
                    if (d is StructDecl && !needsStructReceiver(d)) { records.add(n) }
                    guestHandles[n] = (if (d is StructDecl) { structBox(n) } else { n }, annotation(d).name ?? n)
                }
                if (d.TestAttr(Attribute.JS_IMPORT) && d is ClassLikeDecl) {
                    foreignHandles[n] = if (d is InterfaceDecl) { "__cj_wasm_proxy_" + n } else { n }
                }
            }
        }
        for (index in 0..pkg.files.size) {
            let file = pkg.files[index]
            let generated = ArrayList<Decl>()
            let helpers = HashSet<String>()
            let suffix = "_" + index.toString()
            func descriptor(t: String): Bool {
                if (copiedValue(t)) { return true }
                if (!t.startsWith("Option<")) { return false }
                let item = jsInner(t)
                return guestHandles.contains(item) || foreignHandles.contains(item) || descriptor(item)
            }
            func register(t: String, direction: String): Unit {
                let name = helperName(direction, t) + suffix
                if (!helpers.add(name)) { return }
                let direct = guestHandles.contains(t)
                let item = if (direct) { t } else if (t.startsWith("Option<")) { jsInner(t) } else { "" }
                if (!item.isEmpty() && descriptor(item)) { register(item, direction) }
                var readItem: Option<(Expr) -> Expr> = None
                var writeItem: Option<() -> Expr> = None
                var releaseItem: Option<(Expr) -> Expr> = None
                if (let Some(proxy) <- foreignHandles.get(item)) {
                    readItem = Some({ slot: Expr =>
                        wasmCallName(proxy, [wasmCallName("__cj_wasm_keep", [slot]), CreateUnitExpr()])
                    })
                    writeItem = Some({ =>
                        wasmCallName("__cj_wasm_keep", [CreateMemberAccess(CreateRefExpr("x"), tokenProperty)])
                    })
                    releaseItem = Some({ slot: Expr =>
                        wasmCallName("__cj_wasm_host_release", [slot])
                    })
                } else if (let Some((holder, tag)) <- guestHandles.get(item)) {
                    let derefName = helperName("deref", item) + suffix
                    let acquireName = helperName("acquire", item) + suffix
                    readItem = Some({ slot: Expr =>
                        let derefCall: Expr = wasmCallName(derefName, [slot])
                        if (holder == item) { derefCall } else { CreateMemberAccess(derefCall, "value") }
                    })
                    writeItem = Some({ =>
                        let arg: Expr = if (holder == item) { CreateRefExpr("x") } else { wasmCallName(holder, [CreateRefExpr("x")]) }
                        wasmCallName(acquireName, [arg])
                    })
                    if (direction != "free") {
                        let op = if (direction == "read") { "deref" } else { "acquire" }
                        let fn = helperName(op, item) + suffix
                        if (helpers.add(fn)) {
                            let hook = if (direction == "read") {
                                wasmForeignFunc(fn,
                                    ArrayList<FuncParam>([CreateFuncParam("id", PrimitiveType("UInt32"), None, None)]),
                                    CreateRefType(holder), file.begin)
                            } else {
                                wasmForeignFunc(fn,
                                    ArrayList<FuncParam>([CreateFuncParam("value", CreateRefType(holder), None, None)]),
                                    PrimitiveType("UInt32"), file.begin)
                            }
                            hook.isWasmJsHandleIntrinsic = true
                            hook.EnableAttr(Attribute.JS_IMPORT)
                            rawImports.add(hook)
                            handleHooks[hook] = (op, tag)
                            generated.add(hook)
                        }
                    }
                }
                let nested = !item.isEmpty() && descriptor(item)
                let helperDecl = if (direct) {
                    if (direction == "read") {
                        wasmFunc(name,
                            ArrayList<FuncParam>([CreateFuncParam("token", PrimitiveType("UInt32"), None, None)]),
                            wasmTypeFromString(t),
                            ArrayList<Node>([wasmUnsafeBlock(ArrayList<Node>([readItem.getOrThrow()(CreateRefExpr("token"))]))]),
                            file.begin, isPrivate: true)
                    } else {
                        wasmFunc(name,
                            ArrayList<FuncParam>([CreateFuncParam("x", wasmTypeFromString(t), None, None)]),
                            PrimitiveType("UInt32"),
                            ArrayList<Node>([wasmUnsafeBlock(ArrayList<Node>([writeItem.getOrThrow()()]))]),
                            file.begin, isPrivate: true)
                    }
                } else if (direction == "free") {
                    buildDescriptorFree(name, t, suffix, nested, releaseItem, file.begin)
                } else if (direction == "read") {
                    buildDescriptorRead(name, t, suffix, nested, readItem, file.begin)
                } else {
                    buildDescriptorWrite(name, t, suffix, nested, writeItem, file.begin)
                }
                generated.add(helperDecl)
            }
            for (d in file.decls where d is FuncDecl && (d.TestAnyAttr(Attribute.JS_EXPORT, Attribute.JS_IMPORT) ||
                bridges.contains(d.objectId))) {
                let f = (d as FuncDecl).getOrThrow()
                let body = f.funcBody.getOrThrow()
                let ret = body.retType ?? continue
                let rt = types.name(ret)
                let imported = d.TestAttr(Attribute.JS_IMPORT)
                var needed = descriptor(rt) || (imported && guestHandles.contains(rt))
                let params = ArrayList<FuncParam>()
                let args = ArrayList<FuncArg>()
                let sourceParams = body.paramLists[0].params
                let paramTypes = sourceParams.toArray().map { p => types.name(p.typeNode.getOrThrow()) }
                for (i in 0..sourceParams.size) {
                    let node = sourceParams[i].typeNode.getOrThrow()
                    let t = paramTypes[i]
                    let direct = imported && guestHandles.contains(t)
                    let copied = descriptor(t) || direct
                    needed = needed || copied
                    let label = "$arg_" + i.toString()
                    let v = CreateRefExpr(label)
                    params.add(CreateFuncParam(label, if (direct) { PrimitiveType("UInt32") } else if (copied) { rawType() }
                        else { (ASTCloner.Clone(node) as Type).getOrThrow() }, None, None))
                    if (copied) {
                        register(t, if (imported) { "write" } else { "read" })
                        if (imported && !direct) { register(t, "free") }
                    }
                    args.add(CreateFuncArg(if (copied) { conversion(helperName("read", t) + suffix, v) } else { v }))
                }
                if (!needed) { continue }
                if (descriptor(rt) || (imported && guestHandles.contains(rt))) { register(rt, if (imported) { "read" } else { "write" }) }
                if (d.TestAttr(Attribute.JS_IMPORT)) {
                    if (d.TestAttr(Attribute.FOREIGN)) {
                        importBridge(f, suffix, params, generated, file, descriptor, rt, paramTypes)
                    }
                    continue
                }
                let call = CreateCallExpr(CreateRefExpr(f.identifier.Val()), args)
                let adapter = bridgeFunction("$js_transport_" + adapters.size.toString(), f, params,
                    if (descriptor(rt)) { rawType() } else { (ASTCloner.Clone(ret) as Type).getOrThrow() },
                    if (descriptor(rt)) { conversion(helperName("write", rt) + suffix, call) } else { call })
                adapters.add(f, adapter)
                generated.add(adapter)
            }
            for (d in generated) { attachJsDecl(d, file, pkg.fullPackageName); file.decls.add(d) }
        }
    }

    private func importBridge(f: FuncDecl, suffix: String, params: ArrayList<FuncParam>, generated: ArrayList<Decl>,
        file: File, descriptor: (String) -> Bool, rt: String, paramTypes: Array<String>): Unit {
        let body = f.funcBody.getOrThrow()
        let ret = body.retType.getOrThrow()
        let releaseResult = descriptor(rt) || records.contains(rt)
        let name = "$wasm_import_" + adapters.size.toString() + suffix
        let signature = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]),
            if (guestHandles.contains(rt)) { PrimitiveType("UInt32") } else if (descriptor(rt)) { rawType() }
            else { (ASTCloner.Clone(ret) as Type).getOrThrow() }, None, None)
        let raw = CreateFuncDecl(name, signature, None)
        CopyBasicInfo(f, raw)
        for (attr in [Attribute.GLOBAL, Attribute.FOREIGN, Attribute.C, Attribute.JS_IMPORT]) { raw.EnableAttr(attr) }
        signature.EnableAttr(Attribute.C)
        adapters.add(f, raw)
        rawImports.add(raw)
        generated.add(raw)

        let callArgs = ArrayList<FuncArg>()
        let scopedArgs = ArrayList<(String, String, String)>()
        for (i in 0..body.paramLists[0].params.size) {
            let p = body.paramLists[0].params[i]
            let t = paramTypes[i]
            let variable = p.identifier.Val()
            if (descriptor(t)) {
                let tmp = "$arg_" + i.toString()
                scopedArgs.add((tmp, t, variable))
                callArgs.add(CreateFuncArg(CreateRefExpr(tmp)))
            } else if (guestHandles.contains(t)) {
                callArgs.add(CreateFuncArg(wasmCallName(helperName("write", t) + suffix, [CreateRefExpr(variable)])))
            } else {
                callArgs.add(CreateFuncArg(CreateRefExpr(variable)))
            }
        }
        let callExpr = CreateCallExpr(CreateRefExpr(name), callArgs)
        let release = name + "_release"
        var innerNodes = ArrayList<Node>()
        if (releaseResult) {
            innerNodes.add(wasmLet("$result", callExpr))
            let tryResult = TryExpr()
            tryResult.EnableAttr(Attribute.COMPILER_ADD)
            tryResult.tryBlock = CreateBlock(ArrayList<Node>([
                wasmCallName(helperName("read", rt) + suffix, [CreateRefExpr("$result")])
            ]))
            tryResult.finallyBlock = CreateBlock(ArrayList<Node>([
                wasmCallName(release, [CreateRefExpr("$result")])
            ]))
            innerNodes.add(tryResult)
        } else if (guestHandles.contains(rt)) {
            innerNodes.add(wasmCallName(helperName("read", rt) + suffix, [callExpr]))
        } else {
            innerNodes.add(callExpr)
        }
        var idx = scopedArgs.size
        while (idx > 0) {
            idx--
            let (tmp, t, variable) = scopedArgs[idx]
            let tryArg = TryExpr()
            tryArg.EnableAttr(Attribute.COMPILER_ADD)
            tryArg.tryBlock = CreateBlock(innerNodes)
            tryArg.finallyBlock = CreateBlock(ArrayList<Node>([
                wasmCallName(helperName("free", t) + suffix, [CreateRefExpr(tmp)])
            ]))
            innerNodes = ArrayList<Node>([
                wasmLet(tmp, wasmCallName(helperName("write", t) + suffix, [CreateRefExpr(variable)])),
                tryArg
            ])
        }
        let wrapperBody = CreateBlock(ArrayList<Node>([wasmUnsafeBlock(innerNodes)]))
        wasmSetPos(wrapperBody, f.end)
        body.body = wrapperBody
        attachJsDecl(f, file, f.fullPackageName)
        makeManaged(f)
        body.DisableAttr(Attribute.C)
        if (releaseResult) {
            let free = wasmForeignFunc(release,
                ArrayList<FuncParam>([CreateFuncParam("p",
                    if (records.contains(rt)) { PrimitiveType("UInt32") } else { rawType() }, None, None)]),
                PrimitiveType("Unit"), f.end)
            free.EnableAttr(Attribute.C)
            free.EnableAttr(Attribute.JS_IMPORT)
            free.funcBody.getOrThrow().EnableAttr(Attribute.C)
            rawImports.add(free)
            generated.add(free)
            releases.add(free)
        }
    }
}

private func buildDescriptorFree(name: String, t: String, suffix: String, nested: Bool,
    releaseItem: Option<(Expr) -> Expr>, pos: Position): FuncDecl {
    let nodes = ArrayList<Node>()
    let pPlus8 = CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)
    if (nested) {
        let innerRead = wasmMethodCall(wasmPointerCast(rawType(), pPlus8), "read", [])
        let cond = CreateBinaryExpr(
            CreateUnaryExpr(wasmMethodCall(CreateRefExpr("p"), "isNull", []), TokenKind.NOT),
            CreateBinaryExpr(wasmMethodCall(CreateRefExpr("p"), "read", []), wasmIntLit("0u8"), TokenKind.NOTEQ),
            TokenKind.AND)
        nodes.add(CreateIfExpr(cond, CreateBlock(ArrayList<Node>([
            wasmCallName(helperName("free", jsInner(t)) + suffix, [innerRead])
        ]))))
    } else if (let Some(release) <- releaseItem) {
        let slotRead = wasmMethodCall(wasmPointerCast(PrimitiveType("UInt32"), pPlus8), "read", [])
        let cond = CreateBinaryExpr(
            CreateUnaryExpr(wasmMethodCall(CreateRefExpr("p"), "isNull", []), TokenKind.NOT),
            CreateBinaryExpr(wasmMethodCall(CreateRefExpr("p"), "read", []), wasmIntLit("0u8"), TokenKind.NOTEQ),
            TokenKind.AND)
        nodes.add(CreateIfExpr(cond, CreateBlock(ArrayList<Node>([release(slotRead)]))))
    }
    nodes.add(wasmMethodCall(CreateRefExpr("LibC"), "free", [CreateRefExpr("p")]))
    return wasmFunc(name, ArrayList<FuncParam>([CreateFuncParam("p", rawType(), None, None)]),
        PrimitiveType("Unit"), ArrayList<Node>([wasmUnsafeBlock(nodes)]), pos, isPrivate: true)
}

private func buildDescriptorRead(name: String, t: String, suffix: String, nested: Bool,
    readItem: Option<(Expr) -> Expr>, pos: Position): FuncDecl {
    let nodes = ArrayList<Node>()
    if (t.startsWith("Option<")) {
        let item = jsInner(t)
        let reprType: Type = if (readItem.isSome()) { PrimitiveType("UInt32") }
            else if (nested) { rawType() }
            else if (item == "Bool") { PrimitiveType("UInt8") }
            else { wasmTypeFromString(item) }
        let load = wasmMethodCall(
            wasmPointerCast(reprType, CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
            "read", [])
        let lift: Expr = if (let Some(read) <- readItem) { read(load) }
            else if (nested) { wasmCallName(helperName("read", item) + suffix, [load]) }
            else if (item == "Bool") { CreateBinaryExpr(load, wasmIntLit("0"), TokenKind.NOTEQ) }
            else { load }
        nodes.add(CreateIfExpr(
            CreateBinaryExpr(wasmMethodCall(CreateRefExpr("p"), "read", []), wasmIntLit("0"), TokenKind.EQUAL),
            CreateBlock(ArrayList<Node>([CreateRefExpr("None")])),
            CreateBlock(ArrayList<Node>([wasmCallName("Some", [lift])])),
            None))
    } else {
        let str = t == "String"
        let startExpr: Expr = if (str) {
            wasmTypeConv("Int64", wasmMethodCall(
                wasmPointerCast(PrimitiveType("UInt32"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("4"), TokenKind.ADD)),
                "read", []))
        } else {
            wasmMethodCall(
                wasmPointerCast(PrimitiveType("Int64"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
                "read", [])
        }
        let lenExpr: Expr = if (str) {
            wasmTypeConv("Int64", wasmMethodCall(
                wasmPointerCast(PrimitiveType("UInt32"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
                "read", []))
        } else {
            wasmMethodCall(
                wasmPointerCast(PrimitiveType("Int64"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("16"), TokenKind.ADD)),
                "read", [])
        }
        let dataPtr = CreateBinaryExpr(
            CreateBinaryExpr(wasmMethodCall(wasmPointerCast(rawType(), CreateRefExpr("p")), "read", []),
                wasmIntLit("16"), TokenKind.ADD),
            startExpr, TokenKind.ADD)
        nodes.add(wasmLet("data", dataPtr))
        nodes.add(wasmLet("count", lenExpr))
        nodes.add(wasmLet("bytes", CreateCallExpr(
            wasmGenericRef("Array", [PrimitiveType("UInt8")]),
            ArrayList<FuncArg>([
                CreateFuncArg(CreateRefExpr("count")),
                CreateFuncArg(wasmIntLit("0u8"), "repeat")
            ]))))
        nodes.add(wasmLet("h", wasmCallName("acquireArrayRawData", [CreateRefExpr("bytes")])))
        nodes.add(wasmLet("i", wasmIntLit("0i64"), isVar: true))
        let dstAddr = CreateBinaryExpr(CreateMemberAccess(CreateRefExpr("h"), "pointer"), CreateRefExpr("i"), TokenKind.ADD)
        let srcAddr = CreateBinaryExpr(CreateRefExpr("data"), CreateRefExpr("i"), TokenKind.ADD)
        nodes.add(wasmWhile(
            CreateBinaryExpr(CreateRefExpr("i"), CreateRefExpr("count"), TokenKind.LT),
            ArrayList<Node>([
                wasmMethodCall(dstAddr, "write", [wasmMethodCall(srcAddr, "read", [])]),
                wasmIncr(CreateRefExpr("i"))
            ])))
        nodes.add(wasmCallName("releaseArrayRawData", [CreateRefExpr("h")]))
        nodes.add(if (str) {
            wasmMethodCall(CreateRefExpr("String"), "withRawData", [CreateRefExpr("bytes")])
        } else {
            CreateRefExpr("bytes")
        })
    }
    return wasmFunc(name, ArrayList<FuncParam>([CreateFuncParam("p", rawType(), None, None)]),
        wasmTypeFromString(t), ArrayList<Node>([wasmUnsafeBlock(nodes)]), pos, isPrivate: true)
}

private func buildDescriptorWrite(name: String, t: String, suffix: String, nested: Bool,
    writeItem: Option<() -> Expr>, pos: Position): FuncDecl {
    let nodes = ArrayList<Node>()
    if (t.startsWith("Option<")) {
        let item = jsInner(t)
        let reprType: Type = if (writeItem.isSome()) { PrimitiveType("UInt32") }
            else if (nested) { rawType() }
            else if (item == "Bool") { PrimitiveType("UInt8") }
            else { wasmTypeFromString(item) }
        let lower: Expr = if (let Some(write) <- writeItem) { write() }
            else if (nested) { wasmCallName(helperName("write", item) + suffix, [CreateRefExpr("x")]) }
            else if (item == "Bool") {
                CreateIfExpr(CreateRefExpr("x"),
                    CreateBlock(ArrayList<Node>([wasmIntLit("1u8")])),
                    CreateBlock(ArrayList<Node>([wasmIntLit("0u8")])), None)
            } else { CreateRefExpr("x") }
        nodes.add(wasmLet("p", CreateCallExpr(
            wasmGenericMember(CreateRefExpr("LibC"), "malloc", [PrimitiveType("UInt8")]),
            ArrayList<FuncArg>([CreateFuncArg(wasmIntLit("16"), "count")]))))
        nodes.add(CreateIfExpr(
            wasmMethodCall(CreateRefExpr("p"), "isNull", []),
            CreateBlock(ArrayList<Node>([CreateReturnExpr(CreateRefExpr("p"))]))))
        nodes.add(wasmMethodCall(
            wasmPointerCast(PrimitiveType("UInt64"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
            "write", [wasmIntLit("0u64")]))
        let somePat = EnumPattern()
        somePat.constructor = CreateRefExpr("Some")
        somePat.patterns.add(VarOrEnumPattern(SrcIdentifier("x")))
        let letCond = LetPatternDestructor()
        letCond.patterns.add(somePat)
        letCond.initializer = CreateRefExpr("v")
        let thenBlock = CreateBlock(ArrayList<Node>([
            wasmMethodCall(CreateRefExpr("p"), "write", [wasmIntLit("1u8")]),
            wasmMethodCall(
                wasmPointerCast(reprType, CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
                "write", [lower])
        ]))
        let elseBlock = CreateBlock(ArrayList<Node>([
            wasmMethodCall(CreateRefExpr("p"), "write", [wasmIntLit("0u8")])
        ]))
        nodes.add(CreateIfExpr(letCond, thenBlock, elseBlock, None))
        nodes.add(CreateRefExpr("p"))
    } else {
        let str = t == "String"
        nodes.add(wasmLet("data", if (str) { wasmMethodCall(CreateRefExpr("v"), "rawData", []) } else { CreateRefExpr("v") }))
        nodes.add(wasmLet("p", CreateCallExpr(
            wasmGenericMember(CreateRefExpr("LibC"), "malloc", [PrimitiveType("UInt8")]),
            ArrayList<FuncArg>([CreateFuncArg(
                CreateBinaryExpr(wasmIntLit("40"), CreateMemberAccess(CreateRefExpr("data"), "size"), TokenKind.ADD),
                "count")]))))
        nodes.add(CreateIfExpr(
            wasmMethodCall(CreateRefExpr("p"), "isNull", []),
            CreateBlock(ArrayList<Node>([CreateReturnExpr(CreateRefExpr("p"))]))))
        nodes.add(wasmLet("raw", CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("24"), TokenKind.ADD)))
        nodes.add(wasmMethodCall(wasmPointerCast(rawType(), CreateRefExpr("p")), "write", [CreateRefExpr("raw")]))
        nodes.add(wasmMethodCall(wasmPointerCast(PrimitiveType("UInt64"), CreateRefExpr("raw")), "write", [wasmIntLit("0u64")]))
        nodes.add(wasmMethodCall(
            wasmPointerCast(PrimitiveType("Int64"), CreateBinaryExpr(CreateRefExpr("raw"), wasmIntLit("8"), TokenKind.ADD)),
            "write", [CreateMemberAccess(CreateRefExpr("data"), "size")]))
        if (str) {
            nodes.add(wasmMethodCall(
                wasmPointerCast(PrimitiveType("UInt32"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("4"), TokenKind.ADD)),
                "write", [wasmIntLit("0u32")]))
            nodes.add(wasmMethodCall(
                wasmPointerCast(PrimitiveType("UInt32"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
                "write", [wasmTypeConv("UInt32", CreateMemberAccess(CreateRefExpr("data"), "size"))]))
        } else {
            nodes.add(wasmMethodCall(
                wasmPointerCast(PrimitiveType("Int64"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("8"), TokenKind.ADD)),
                "write", [wasmIntLit("0i64")]))
            nodes.add(wasmMethodCall(
                wasmPointerCast(PrimitiveType("Int64"), CreateBinaryExpr(CreateRefExpr("p"), wasmIntLit("16"), TokenKind.ADD)),
                "write", [CreateMemberAccess(CreateRefExpr("data"), "size")]))
        }
        nodes.add(wasmLet("h", wasmCallName("acquireArrayRawData", [CreateRefExpr("data")])))
        nodes.add(wasmLet("i", wasmIntLit("0i64"), isVar: true))
        let dstAddr = CreateBinaryExpr(
            CreateBinaryExpr(CreateRefExpr("raw"), wasmIntLit("16"), TokenKind.ADD),
            CreateRefExpr("i"), TokenKind.ADD)
        let srcAddr = CreateBinaryExpr(CreateMemberAccess(CreateRefExpr("h"), "pointer"), CreateRefExpr("i"), TokenKind.ADD)
        nodes.add(wasmWhile(
            CreateBinaryExpr(CreateRefExpr("i"), CreateMemberAccess(CreateRefExpr("data"), "size"), TokenKind.LT),
            ArrayList<Node>([
                wasmMethodCall(dstAddr, "write", [wasmMethodCall(srcAddr, "read", [])]),
                wasmIncr(CreateRefExpr("i"))
            ])))
        nodes.add(wasmCallName("releaseArrayRawData", [CreateRefExpr("h")]))
        nodes.add(CreateRefExpr("p"))
    }
    return wasmFunc(name, ArrayList<FuncParam>([CreateFuncParam("v", wasmTypeFromString(t), None, None)]),
        rawType(), ArrayList<Node>([wasmUnsafeBlock(nodes)]), pos, isPrivate: true)
}
