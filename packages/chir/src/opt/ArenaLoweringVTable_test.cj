package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.BCHIR
import cjcj::chir.ser.ArenaTestWireBytes
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager

@Test
class ArenaLoweringVTableTest {
    @TestCase
    public func vtableUpdateResolvesVirtualOffset(): Unit {
        let f = LoweringFixture()
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Dispatch")
        let ty = f.c.GetClassTy(cls, [])
        f.b.SetNominalType(cls, ty)
        f.DefAttr(cls, Attribute.VIRTUAL)
        let ref = f.c.GetRefTy(ty)
        let (method, entry) = f.Define("target", parameters: [ref])
        f.Exit(entry)
        method.EnableAttr(Attribute.VIRTUAL)
        method.EnableAttr(Attribute.PUBLIC)
        f.Method(cls, method)
        let (host, block) = f.Define("callVirtual", parameters: [ref])
        block.emit.CreateInvoke(f.c.GetUnitTy(), ArenaInvokeContext(host.Ref(method), host.Param(0),
            ArenaCallContext(thisType: Some(ref))), block.id)
        f.Exit(block)
        let arena = f.Finish()
        let pass = ArenaVTable(arena)
        pass.CreateDeclarationTables(arena.definitions, 8)
        pass.UpdateFuncCall()
        let body = LoweringBody(arena, host).Freeze(verify: true)
        let expr = body.ReadBlock(LoweringEntry(body)).firstExpr
        let payload = ArenaExprWords(body, expr)
        @Expect(payload[3], 1u64)
        @Expect(payload[4], 0u64)
    }

    private func GenericVTableInterface(f: LoweringFixture, name: String): (ChirTypeId, ChirTypeId) {
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, name, source: name, isClass: false)
        let param = f.c.InternGenericType(name + "_T", "T")
        f.Generic(def, param)
        f.DefAttr(def, Attribute.GENERIC)
        let ty = f.c.GetClassTy(def, [param])
        f.b.SetNominalType(def, ty)
        (ty, param)
    }

    @TestCase
    func vtableAncestorCacheReusesInstantiationsWithinTheirTypeScope(): Unit {
        let f = LoweringFixture()
        let types = f.c
        let (parent, _) = GenericVTableInterface(f, "CacheParent")
        let (child, param) = GenericVTableInterface(f, "CacheChild")
        let parentDef = types.ReadType(parent).defId
        let childDef = types.ReadType(child).defId
        let declaredParent = types.GetClassTy(parentDef, [param])
        f.Parent(childDef, declaredParent)
        let int = types.GetInt64Ty()
        let bool = types.GetBoolTy()
        let otherArg = types.GetInt32Ty()
        let childInt = types.GetClassTy(childDef, [int])
        let childBool = types.GetClassTy(childDef, [bool])
        let modalChildInt = types.WithModal(childInt, 1)
        let parentInt = types.GetClassTy(parentDef, [int])
        let parentBool = types.GetClassTy(parentDef, [bool])
        let hierarchy = ArenaTypeHierarchy(types, pkg: f.pkg)
        let lookup = { ty: ChirTypeId => VTableInstantiatedAncestors(types, hierarchy, ty) }
        let stable = ArrayList<ArrayList<ChirTypeId>>()
        let provisionalIds = ArrayList<ChirTypeId>()

        types.RunTypeWorkers(4, 1, { i, _ =>
            if (i == 0) {
                let ancestors = lookup(childInt)
                @Expect(ancestors.toArray(), [parentInt])
                @Expect(refEq(ancestors, lookup(childInt)))
                @Expect(lookup(childBool).toArray(), [parentBool])
                @Expect(lookup(modalChildInt).toArray(), [declaredParent])
                stable.add(ancestors)
            } else if (i == 1) {
                @Expect(refEq(stable[0], lookup(childInt)))
            } else if (i == 2) {
                let provisional = types.WithModal(childInt, 2)
                @Expect(ArenaIsProvisionalId(provisional))
                @Expect(lookup(provisional).toArray(), [declaredParent])
                provisionalIds.add(provisional)
            } else {
                let other = types.GetClassTy(childDef, [otherArg])
                @Assert(other, provisionalIds[0])
                @Expect(lookup(other).toArray(), [types.GetClassTy(parentDef, [otherArg])])
            }
        }, { _, _ => () })
    }

    private func VTableTestMethod(f: LoweringFixture, owner: ChirTypeId, name: String, symbol: String, param: ChirTypeId,
        modal!: ModalInfo = ModalInfo(), abstractMethod!: Bool = false): OptFn {
        let receiver = f.c.GetRefTy(f.c.WithModal(owner, UInt8(modal.HashIndex())))
        let sig = f.c.GetFuncTy([receiver, param], f.c.GetBoolTy())
        let method = f.b.Declare(sig, symbol, srcCodeIdentifier: name)
        method.EnableAttr(Attribute.PUBLIC)
        if (abstractMethod) { method.EnableAttr(Attribute.ABSTRACT) }
        f.Method(f.c.ReadType(owner).defId, method)
        method
    }

    private func VTableImplementations(types: ChirTypeArena, owner: ChirTypeId, parent: ChirTypeId): Array<FuncId> {
        VTableImplementations(types, types.ReadDefinition(types.ReadType(owner).defId), parent)
    }

    private func VTableImplementations(types: ChirTypeArena, def: DefSlot, parent: ChirTypeId): Array<FuncId> {
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            if (table.parent == parent) {
                return Array<FuncId>(Int64(table.methods.len), { j =>
                    types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(j))).implementation
                })
            }
        }
        []
    }

    @TestCase
    public func vtableValueAbiChecksNominalIdentityArraySizeAndFunctionFlags(): Unit {
        let types = ChirTypeArena()
        let int = types.GetInt64Ty()
        let left = types.GetStructTy(0, [int])
        let right = types.GetStructTy(1, [int])
        @Expect(!VTableAbiMatch(types, left, right, false))
        @Expect(!VTableAbiMatch(types, types.GetEnumTy(2, []), types.GetEnumTy(3, []), true))
        @Expect(!VTableAbiMatch(types, types.GetTupleTy([types.GetVArrayTy(int, 2)]),
            types.GetTupleTy([types.GetVArrayTy(int, 8)]), true))
        @Expect(!VTableAbiMatch(types, types.GetFuncTy([int], int, isCFunc: true),
            types.GetFuncTy([int], int, isCFunc: true, hasVarArg: true), false))
        @Expect(VTableAbiMatch(types, types.GetRefTy(left), types.GetRefTy(right), false))
    }

    private func SiblingExtension(f: LoweringFixture, owner: DefId, name: String, bounds: Array<ChirTypeId>,
        parent: ChirTypeId): DefId {
        let param = f.c.InternGenericType(name + "_T", "T")
        if (!bounds.isEmpty()) { f.c.SetGenericBounds(param, bounds) }
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, name)
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, param)
        f.b.SetNominalType(ext, f.c.GetClassTy(owner, [param]))
        f.Parent(ext, parent)
        ext
    }

    private func SiblingMethod(f: LoweringFixture, owner: DefId, name: String, symbol: String,
        abstractMethod!: Bool = false): FuncId {
        let receiver = f.c.GetRefTy(f.c.ReadDefinition(owner).typeId)
        let method = f.b.Declare(f.c.GetFuncTy([receiver], f.c.GetInt64Ty()), symbol, srcCodeIdentifier: name)
        method.EnableAttr(Attribute.PUBLIC)
        if (abstractMethod) { method.EnableAttr(Attribute.ABSTRACT) }
        f.Method(owner, method)
        method.id
    }

    private func GenericBox(f: LoweringFixture, name: String): DefId {
        let owner = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, name)
        let param = f.c.InternGenericType(name + "_T", "T")
        f.DefAttr(owner, Attribute.GENERIC)
        f.Generic(owner, param)
        f.b.SetNominalType(owner, f.c.GetClassTy(owner, [param]))
        owner
    }

    @TestCase
    public func multiBoundExtensionInheritsSiblingImplementationFromEitherBound(): Unit {
        let f = LoweringFixture()
        let a = InterfaceType(f, "A", f.pkg.name)
        let b = InterfaceType(f, "B", f.pkg.name)
        let foo = InterfaceType(f, "HasFoo", f.pkg.name)
        let bar = InterfaceType(f, "HasBar", f.pkg.name)
        f.Parent(f.c.ReadType(bar).defId, foo)
        SiblingMethod(f, f.c.ReadType(foo).defId, "foo", "abstractFoo", abstractMethod: true)
        SiblingMethod(f, f.c.ReadType(bar).defId, "bar", "abstractBar", abstractMethod: true)
        let box = GenericBox(f, "Box")
        let sibling = SiblingExtension(f, box, "BoxFoo", [a], foo)
        let implementation = SiblingMethod(f, sibling, "foo", "boxFoo")
        let ext = SiblingExtension(f, box, "BoxBar", [a, b], bar)
        let own = SiblingMethod(f, ext, "bar", "boxBar")
        let pkg = f.Finish()
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let def = f.c.ReadDefinition(ext)
        @Expect(VTableImplementations(f.c, def, foo), [implementation])
        @Expect(VTableImplementations(f.c, def, bar), [own])
        @Expect(ArenaIsSubtype(f.c, f.c.TypeArgument(def.extendedType, 0), b))
    }

    @TestCase
    public func unboundedExtensionKeepsDefaultInsteadOfConstrainedSiblingOverride(): Unit {
        let f = LoweringFixture()
        let special = InterfaceType(f, "Special", f.pkg.name)
        let base = InterfaceType(f, "Base", f.pkg.name)
        let sub = InterfaceType(f, "Sub", f.pkg.name)
        f.Parent(f.c.ReadType(sub).defId, base)
        let fallback = SiblingMethod(f, f.c.ReadType(base).defId, "pick", "defaultPick")
        let wrap = GenericBox(f, "Wrap")
        let sibling = SiblingExtension(f, wrap, "WrapBase", [special], base)
        SiblingMethod(f, sibling, "pick", "specialPick")
        let ext = SiblingExtension(f, wrap, "WrapSub", [], sub)
        let pkg = f.Finish()
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        @Expect(VTableImplementations(f.c, f.c.ReadDefinition(ext), base), [fallback])
    }

    @TestCase
    public func modalGenericOperatorsReuseEqualAndNotEqualSlots(): Unit {
        let f = LoweringFixture()
        let (equal, equalT) = GenericVTableInterface(f, "Equal")
        let (notEqual, notEqualT) = GenericVTableInterface(f, "NotEqual")
        let (equatable, equatableT) = GenericVTableInterface(f, "Equatable")
        let (comparable, comparableT) = GenericVTableInterface(f, "Comparable")
        let inheritedEqual = f.c.GetClassTy(f.c.ReadType(equal).defId, [comparableT])
        let inheritedNotEqual = f.c.GetClassTy(f.c.ReadType(notEqual).defId, [equatableT])
        f.Parent(f.c.ReadType(comparable).defId, inheritedEqual)
        f.Parent(f.c.ReadType(equatable).defId, inheritedNotEqual)

        let modes = [ModalInfo(), ModalInfo(CHIRMode.MUST), ModalInfo(CHIRMode.MAYBE)]
        let comparableArgs = modes.map({ mode => f.ModalBinder(comparableT, mode) })
        let equalMethods = ArrayList<OptFn>()
        let equatableMethods = ArrayList<OptFn>()
        for (i in 0..modes.size) {
            let mode = modes[i]
            let suffix = i.toString()
            equalMethods.add(VTableTestMethod(f, equal, "==", "equal" + suffix, f.ModalBinder(equalT, mode),
                modal: mode, abstractMethod: true))
            VTableTestMethod(f, notEqual, "!=", "notEqual" + suffix, f.ModalBinder(notEqualT, mode),
                modal: mode, abstractMethod: true)
            equatableMethods.add(VTableTestMethod(f, equatable, "!=", "equatable" + suffix,
                f.ModalBinder(equatableT, mode), modal: mode))
            VTableTestMethod(f, comparable, "<", "less" + suffix, comparableArgs[i],
                modal: mode, abstractMethod: true)
            VTableTestMethod(f, comparable, ">", "greater" + suffix, comparableArgs[i],
                modal: mode, abstractMethod: true)
        }
        let localT = comparableArgs[2]
        let equalMaybe = VTableTestMethod(f, comparable, "==", "comparableEqual", localT, modal: modes[2])

        let pkg = f.Finish()
        let types = pkg.typeArena
        let local = types.ReadType(localT)
        let plain = types.ReadType(comparableT)
        @Assert(local.binderId != plain.binderId)
        @Assert(local.nameId, plain.nameId)
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)

        @Expect(VTableImplementations(types, comparable, comparable).size, 6)
        @Expect(VTableImplementations(types, comparable, inheritedEqual),
            [equalMethods[0].id, equalMethods[1].id,
                equalMaybe.id])
        @Expect(VTableImplementations(types, equatable, equatable).size, 0)
        @Expect(VTableImplementations(types, equatable, inheritedNotEqual),
            equatableMethods.toArray().map({ method => method.id }))
    }

    @TestCase
    public func nestedModalGenericOverridesKeepDistinctOverloads(): Unit {
        let f = LoweringFixture()
        let (base, baseT) = GenericVTableInterface(f, "NestedBase")
        let (child, childT) = GenericVTableInterface(f, "NestedChild")
        let inherited = f.c.GetClassTy(f.c.ReadType(base).defId, [childT])
        f.Parent(f.c.ReadType(child).defId, inherited)
        let option = f.b.Nominal(CustomDefKind.TYPE_ENUM, f.pkg.name, "Option")
        let optionT = f.c.InternGenericType("Option_T", "T")
        f.Generic(option, optionT)
        f.b.SetNominalType(option, f.c.GetEnumTy(option, [optionT]))
        let nested = { ty: ChirTypeId =>
            f.c.GetTupleTy([f.c.GetEnumTy(option, [ty]), f.c.GetRawArrayTy(ty, 1),
                f.c.GetFuncTy([ty], f.c.GetBoolTy()), f.c.GetRefTy(ty), f.c.GetBoxTy(ty)])
        }
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let declared = nested(f.ModalBinder(baseT, maybe))
        let local = f.ModalBinder(childT, maybe)
        let other = f.ModalBinder(f.c.InternGenericType("NestedChild_U", "U"), maybe)
        let names = ["same", "must", "plain", "otherName"]
        let params: Array<ChirTypeId> = [nested(local), nested(f.ModalBinder(childT, ModalInfo(CHIRMode.MUST))),
            nested(childT), nested(other)]
        let originals = ArrayList<OptFn>()
        let overrides = ArrayList<OptFn>()
        for (i in 0..names.size) {
            let name = names[i]
            originals.add(VTableTestMethod(f, base, name, "base_" + name, declared, abstractMethod: true))
            overrides.add(VTableTestMethod(f, child, name, "child_" + name, params[i]))
        }

        let pkg = f.Finish()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let own = VTableImplementations(types, child, child)
        let inheritedMethods = VTableImplementations(types, child, inherited)
        @Assert(inheritedMethods.size, names.size)
        @Expect(inheritedMethods[0], overrides[0].id)
        @Expect(!own.contains(overrides[0].id))
        for (i in 1..names.size) {
            @Expect(inheritedMethods[i], originals[i].id)
            @Expect(own.contains(overrides[i].id))
        }
    }

    @TestCase
    public func genericOverrideThroughInterfaceExtendKeepsOffsetAndSourceAbi(): Unit {
        let compile = { jobs: Int64 =>
            let f = LoweringFixture()
            let api = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN3ApiE", source: "Api", isClass: false)
            let t = f.c.InternGenericType("Api_T", "T")
            f.Generic(api, t)
            f.DefAttr(api, Attribute.GENERIC)
            let apiType = f.c.GetClassTy(api, [t])
            f.b.SetNominalType(api, apiType)
            let addAbstract = { owner: DefId, ty: ChirTypeId, name: String =>
                let signature = f.c.GetFuncTy([f.c.GetRefTy(ty)], f.c.GetUnitTy())
                let fn = f.b.Declare(signature, "_CN" + name, srcCodeIdentifier: name)
                fn.EnableAttr(Attribute.ABSTRACT)
                fn.EnableAttr(Attribute.PUBLIC)
                f.Method(owner, fn)
                fn
            }
            let size = addAbstract(api, apiType, "size")
            let u = f.c.InternGenericType("Api_map_U", "U")
            let sig = f.c.GetFuncTy([f.c.GetRefTy(apiType), t, u], t)
            let raw = f.b.Declare(sig, "_CN3Api3mapH", srcCodeIdentifier: "map",
                generics: [u])
            raw.EnableAttr(Attribute.ABSTRACT)
            raw.EnableAttr(Attribute.PUBLIC)
            f.Method(api, raw)

            let marker = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN4MarkE", source: "Mark", isClass: false)
            let markerType = f.c.GetClassTy(marker, [])
            f.b.SetNominalType(marker, markerType)
            let enabled = addAbstract(marker, markerType, "enabled")
            let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "MarkApi")
            f.b.SetNominalType(ext, markerType)
            let int = f.c.GetInt64Ty()
            let concreteApi = f.c.GetClassTy(api, [int])
            f.Parent(ext, concreteApi)
            let child = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN5ChildE")
            let childType = f.c.GetClassTy(child, [])
            f.b.SetNominalType(child, childType)
            f.Parent(child, markerType)
            let v = f.c.InternGenericType("Child_map_V", "V")
            let (impl, block) = f.Define("_CN3mapH", parameters: [f.c.GetRefTy(childType), int, v], result: int)
            f.MethodName(impl, "map")
            var implRow = f.c.ReadFunction(impl.id)
            implRow.genericParams = f.c.StoreDeclarationIds([v])
            f.c.SetFunction(impl.id, implRow)
            impl.EnableAttr(Attribute.PUBLIC)
            f.Method(child, impl)
            f.Exit(block)
            let pkg = f.Finish()
            let types = pkg.typeArena
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            let childId = child
            let readSlot = { =>
                let def = types.ReadDefinition(childId)
                @Assert(def.vtables.len, 2u32)
                let apiTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
                @Assert(apiTable.parent, concreteApi)
                @Assert(apiTable.methods.len, 2u32)
                let first = types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 0))
                @Expect(first.implementation, size.id)
                let markerTable = types.ReadVTable(types.DeclarationIdAt(def.vtables, 1))
                @Assert(markerTable.parent, markerType)
                @Assert(markerTable.methods.len, 1u32)
                let last = types.ReadVirtualMethod(types.DeclarationIdAt(markerTable.methods, 0))
                @Expect(last.implementation, enabled.id)
                types.ReadVirtualMethod(types.DeclarationIdAt(apiTable.methods, 1))
            }
            let slot = readSlot()
            @Expect(types.ReadString(slot.name), "map")
            @Assert(slot.implementation, impl.id)
            @Expect(slot.parent, childType)
            @Expect(slot.returnType, int)
            @Expect(types.TypeArgument(slot.signature, 1), int)
            @Expect(types.DeclarationIdAt(slot.genericParams, 0), u)
            @Expect((types.ReadFunction(slot.implementation).attrBits & ArenaAttr(Attribute.FINAL)) != 0)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            let wire = ArenaTestWireBytes(pkg)
            let decoded = LoweringRoundTrip(ArenaExportWirePackage(pkg))
            let decodedChild = decoded.definitions.filter({ id =>
                decoded.types.ReadString(decoded.types.ReadDefinition(id).name) == types.ReadString(types.ReadDefinition(childId).name)
            })
            @Assert(decodedChild.size, 1)
            @Expect(decoded.types.ReadDefinition(decodedChild[0]).vtables.len, 2u32)
            let wrappedSlot = readSlot()
            @Expect(types.ReadString(wrappedSlot.name), "map")
            let wrapper = types.ReadFunction(wrappedSlot.implementation)
            @Expect(types.ReadString(wrapper.name), "@_CVN3mapH$N5ChildE$CN3ApiEl")
            @Expect(wrapper.sourceSignature, sig)
            @Expect(wrapper.genericParams.len, 1u32)
            @Expect(pkg.WrappedRawMethod(wrappedSlot.implementation), Some(impl.id))
            let restored = ChirArenaPackage.BuildFromWirePackage(decoded)
            let restoredId = LoweringFunctionNamed(decoded, "_CVN3mapH$N5ChildE$CN3ApiEl").FunctionId()
            let rawId = restored.WrappedRawMethod(restoredId).getOrThrow()
            @Expect(restored.typeArena.ReadString(restored.typeArena.ReadFunction(rawId).name), "@_CN3mapH")
            let sourceId = LoweringFunctionNamed(decoded, "_CN3Api3mapH").FunctionId()
            @Expect(restored.typeArena.ReadFunction(restoredId).sourceSignature, restored.typeArena.ReadFunction(sourceId).signature)
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    private func InterfaceType(f: LoweringFixture, name: String, packageName: String): ChirTypeId {
        let def = f.b.Nominal(CustomDefKind.TYPE_CLASS, packageName, name, source: name, isClass: false)
        let ty = f.c.GetClassTy(def, [])
        f.b.SetNominalType(def, ty)
        ty
    }

    // extend<T> Carrier<T> <: Enabled where T <: bound. Observe the Enabled slot on
    // a separate class implementing each Carrier<argument>, through the production pass.
    private func ConditionalExtensionTables(f: LoweringFixture, bound: ChirTypeId, arguments: Array<ChirTypeId>): Array<Bool> {
        let enabled = InterfaceType(f, "Enabled", f.pkg.name)
        let sig = f.c.GetFuncTy([f.c.GetRefTy(enabled)], f.c.GetUnitTy())
        let method = f.b.Declare(sig, "enabled", srcCodeIdentifier: "enabled")
        method.EnableAttr(Attribute.PUBLIC)
        method.EnableAttr(Attribute.ABSTRACT)
        f.Method(f.c.ReadType(enabled).defId, method)

        let carrier = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Carrier", isClass: false)
        let u = f.c.InternGenericType("Carrier_U", "U")
        f.DefAttr(carrier, Attribute.GENERIC)
        f.Generic(carrier, u)
        f.b.SetNominalType(carrier, f.c.GetClassTy(carrier, [u]))
        let t = f.c.InternGenericType("Extend_T", "T")
        f.c.SetGenericBounds(t, [bound])
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "EnabledCarrier")
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, t)
        f.b.SetNominalType(ext, f.c.GetClassTy(carrier, [t]))
        f.Parent(ext, enabled)
        let children = Array<DefId>(arguments.size, { i =>
            let child = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Child" + i.toString())
            f.b.SetNominalType(child, f.c.GetClassTy(child, []))
            f.Parent(child, f.c.GetClassTy(carrier, [arguments[i]]))
            child
        })
        let pkg = ChirArenaPackage.BuildFromWirePackage(LoweringRoundTrip(ArenaExportWirePackage(f.Finish())))
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let defs = HashMap<String, DefSlot>()
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            defs[types.ReadString(def.name)] = def
        }
        let enabledId = defs[f.c.ReadString(f.c.ReadDefinition(f.c.ReadType(enabled).defId).name)].typeId
        return children.map({ child =>
            let tables = defs[f.c.ReadString(f.c.ReadDefinition(child).name)].vtables
            for (i in 0..tables.len) {
                if (types.ReadVTable(types.DeclarationIdAt(tables, i)).parent == enabledId) { return true }
            }
            false
        })
    }

    @TestCase
    public func conditionalExtensionChecksReferenceInterfaceBoundOnClassesAndValues(): Unit {
        let f = LoweringFixture()
        let iface = InterfaceType(f, "I", f.pkg.name)
        let cls = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "MyClass")
        let clsTy = f.c.GetClassTy(cls, [])
        f.b.SetNominalType(cls, clsTy)
        f.Parent(cls, iface)
        let int = f.c.GetInt64Ty()
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "IntI")
        f.b.SetNominalType(ext, int)
        f.Parent(ext, iface)
        let generic = f.c.InternGenericType("Bounded", "Bounded")
        f.c.SetGenericBounds(generic, [f.c.GetRefTy(clsTy)])
        let results = ConditionalExtensionTables(f, f.c.GetRefTy(iface), [
            f.c.GetRefTy(clsTy), int, f.c.WithModal(int, 2), generic, f.c.GetBoolTy(), iface
        ])
        @Expect(results, [true, true, true, true, false, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceAnyBound(): Unit {
        let f = LoweringFixture()
        let any = InterfaceType(f, "Any", "std.core")
        f.c.SetAnyDef(f.c.ReadType(any).defId)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(any), [f.c.GetInt64Ty(), f.c.GetRefTy(any), any]),
            [true, true, false])
    }

    @TestCase
    public func conditionalExtensionChecksReferenceCTypeBound(): Unit {
        let f = LoweringFixture()
        let ctype = InterfaceType(f, "CType", "std.core")
        let int = f.c.GetInt64Ty()
        let ref = f.c.GetRefTy(int)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(ctype), [int, ref, f.c.GetRefTy(ref)]), [true, true, false])
    }

    @TestCase
    public func conditionalExtensionForwardsThroughClassSlot(): Unit {
        let f = LoweringFixture()
        let iface = InterfaceType(f, "I", f.pkg.name)
        let int = f.c.GetInt64Ty()
        VTableTestMethod(f, iface, "f", "_CN1I1fHl", int, abstractMethod: true)
        let base = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Base")
        let t = f.c.InternGenericType("Base_T", "T")
        f.Generic(base, t)
        f.DefAttr(base, Attribute.GENERIC)
        f.DefAttr(base, Attribute.VIRTUAL)
        let ty = f.c.GetClassTy(base, [t])
        f.b.SetNominalType(base, ty)
        VTableTestMethod(f, ty, "other", "_CN4Base5otherHl", int).EnableAttr(Attribute.VIRTUAL)
        let method = VTableTestMethod(f, ty, "f", "_CN4Base1fHl", int)
        method.EnableAttr(Attribute.VIRTUAL)
        let u = f.c.InternGenericType("Extend_U", "U")
        f.c.SetGenericBounds(u, [InterfaceType(f, "Bound", f.pkg.name)])
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "ExtendBase")
        f.DefAttr(ext, Attribute.GENERIC)
        f.Generic(ext, u)
        let receiver = f.c.GetClassTy(base, [u])
        f.b.SetNominalType(ext, receiver)
        f.Parent(ext, iface)

        let pkg = f.Finish()
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.CreateWrapperBodiesForDefs(pkg.definitions)
        pass.UpdateFuncCall()
        let tables = f.c.ReadDefinition(ext).vtables
        let table = f.c.ReadVTable(f.c.DeclarationIdAt(tables, 0))
        let wrapper = f.c.ReadVirtualMethod(f.c.DeclarationIdAt(table.methods, 0)).implementation
        @Assert(wrapper != method.id)
        let body = pkg.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        for (expr in 0..body.ExprCount()) {
            if (ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.INVOKE) { continue }
            @Expect(body.ReadValue(body.Operand(expr, 0)).meta, method.id)
            let payload = ArenaExprWords(body, expr)
            @Expect(payload[1], UInt64(receiver))
            @Expect(payload[4], 1u64)
            return
        }
        @Fail("expected virtual dispatch in conditional extension wrapper")
    }

    @TestCase
    public func conditionalExtensionRejectsUnrelatedGenericBound(): Unit {
        let f = LoweringFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.name)
        let child = InterfaceType(f, "ChildInterface", f.pkg.name)
        f.Parent(f.c.ReadType(child).defId, parent)
        let u = f.c.InternGenericType("U", "U")
        @Expect(ConditionalExtensionTables(f, u, [u, child]), [true, false])
    }

    @TestCase
    public func conditionalExtensionUsesFunctionVarianceInTuplesAndClosureEnvironments(): Unit {
        let f = LoweringFixture()
        let parent = InterfaceType(f, "Parent", f.pkg.name)
        let child = InterfaceType(f, "ChildInterface", f.pkg.name)
        f.Parent(f.c.ReadType(child).defId, parent)
        let env = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "ClosureBase")
        f.ClosureClass(env)
        f.DefAttr(env, Attribute.GENERIC)
        f.DefAttr(env, Attribute.ABSTRACT)
        let param = f.c.InternGenericType("Param", "Param")
        let ret = f.c.InternGenericType("Ret", "Ret")
        f.Generic(env, param)
        f.Generic(env, ret)
        f.b.SetNominalType(env, f.c.GetClassTy(env, [param, ret]))
        let narrow = f.c.GetFuncTy([child], parent)
        let wide = f.c.GetFuncTy([parent], child)
        let envType = { arg: ChirTypeId, result: ChirTypeId =>
            f.c.GetClassTy(env, [arg, f.c.GetTupleTy([result])])
        }
        let narrowEnv = envType(child, narrow)
        let closure = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Closure")
        f.ClosureClass(closure)
        let closureTy = f.c.GetClassTy(closure, [])
        f.b.SetNominalType(closure, closureTy)
        f.Parent(closure, envType(parent, wide), superClass: true)
        let wrongParam = f.c.GetFuncTy([f.c.GetInt64Ty()], child)
        let cFunc = f.c.GetFuncTy([parent], child, isCFunc: true)
        @Expect(ConditionalExtensionTables(f, f.c.GetRefTy(narrowEnv), [
            f.c.GetRefTy(closureTy), f.c.GetRefTy(envType(parent, wrongParam)), f.c.GetRefTy(envType(parent, cFunc)), child
        ]), [true, false, false, false])
    }

    @TestCase
    public func pointerExtensionFindsSiblingRegisteredOnGenericPointer(): Unit {
        let f = LoweringFixture()
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN4ReadE", isClass: false)
        let interfaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, interfaceType)
        let declSig = f.c.GetFuncTy([f.c.GetRefTy(interfaceType)], f.c.GetInt64Ty())
        let decl = f.b.Declare(declSig, "_CN4Read4loadH", srcCodeIdentifier: "load")
        decl.EnableAttr(Attribute.PUBLIC)
        decl.EnableAttr(Attribute.ABSTRACT)
        f.Method(iface, decl)
        let t = f.c.InternGenericType("Ptr_T", "T")
        let ptrT = f.c.GetCPointerTy(t)
        let sibling = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "GenericPtr")
        f.DefAttr(sibling, Attribute.GENERIC)
        f.Generic(sibling, t)
        f.b.SetNominalType(sibling, ptrT)
        let (load, block) = f.Define("_CN4loadH", parameters: [ptrT], result: f.c.GetInt64Ty())
        load.EnableAttr(Attribute.PUBLIC)
        f.MethodName(load, "load")
        f.Method(sibling, load)
        f.Exit(block)
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "IntPtrRead")
        let intPtr = f.c.GetCPointerTy(f.c.GetInt64Ty())
        f.b.SetNominalType(ext, intPtr)
        f.Parent(ext, interfaceType)

        let pkg = f.Finish()
        let types = pkg.typeArena
        ArenaVTable(pkg).CreateDeclarationTables(pkg.definitions, 8)
        let def = types.ReadDefinition(ext)
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Assert(table.parent, interfaceType)
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(slot.implementation, load.id)
        @Expect(slot.parent, intPtr)
    }

    private func VirtualWrapperFixture(extraImplementations!: Int64 = 0): (LoweringFixture, DefId, DefId) {
        let f = LoweringFixture()
        let any = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Any", source: "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, [])
        f.b.SetNominalType(any, anyType)
        f.c.SetAnyDef(f.c.ReadType(anyType).defId)
        let base = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "Readable", source: "Readable", isClass: false)
        let baseTy = f.c.GetClassTy(base, [])
        f.b.SetNominalType(base, baseTy)
        let shape = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN6ReaderE")
        let shapeTy = f.c.GetStructTy(shape, [])
        f.b.SetNominalType(shape, shapeTy)
        f.Parent(shape, baseTy)
        let abstractSig = f.c.GetFuncTy([f.c.GetRefTy(baseTy)], f.c.GetUnitTy())
        let method = f.b.Declare(abstractSig, "baseRead", srcCodeIdentifier: "read", packageName: f.pkg.name)
        method.EnableAttr(Attribute.ABSTRACT)
        method.EnableAttr(Attribute.PUBLIC)
        f.Method(base, method)
        let (raw, block) = f.Define("_CN4readHv", parameters: [shapeTy])
        f.MethodName(raw, "read")
        f.Method(shape, raw)
        raw.EnableAttr(Attribute.PUBLIC)
        f.Exit(block)
        f.Table(base, baseTy, method)
        f.Table(shape, baseTy, raw)
        for (i in 0..extraImplementations) {
            let suffix = i.toString()
            let another = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN7Reader" + suffix + "E")
            let ty = f.c.GetStructTy(another, [])
            f.b.SetNominalType(another, ty)
            f.Parent(another, baseTy)
            let (implementation, entry) = f.Define("_CN4readH" + suffix, parameters: [ty])
            f.Method(another, implementation)
            f.MethodName(implementation, "read")
            implementation.EnableAttr(Attribute.PUBLIC)
            f.Exit(entry)
            f.Table(another, baseTy, implementation)
        }
        return (f, shape, base)
    }

    @TestCase
    public func wrapperBodiesAndMetadataMatchAcrossJobs(): Unit {
        let compile = { jobs: Int64 =>
            let (f, _, _) = VirtualWrapperFixture(extraImplementations: 7)
            let pkg = f.Finish()
            let first = pkg.typeArena.FunctionCount()
            let pass = ArenaVTable(pkg)
            pass.CreateDeclarationTables(pkg.definitions, jobs)
            pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: jobs)
            @Assert(pkg.typeArena.FunctionCount(), first + 8)
            let wire = ArenaTestWireBytes(pkg)
            for (id in first..pkg.typeArena.FunctionCount()) {
                let wrapper = pkg.GetBody(id).getOrThrow().Freeze(verify: true)
                @Expect(LoweringKinds(wrapper, LoweringEntry(wrapper)).contains(ExprKindIndex(ExprKind.APPLY)))
                let extra = pkg.wireMetadata.funcs[id]
                @Expect(pkg.typeArena.ReadString(extra.factory), "none")
                @Expect(extra.instances.len, 0u32)
                @Expect(pkg.WrappedRawMethod(id).isSome())
                let annotations = Array<UInt8>(Int64(extra.annotations.len), { i =>
                    pkg.wireMetadata.annotations[extra.annotations.start + UInt32(i)].kind
                })
                @Expect(annotations.contains(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD))
                @Expect(annotations.contains(CHIRFB_ANNOTATION_SKIP_CHECK))
            }
            wire
        }
        @Expect(compile(1) == compile(8))
    }

    @TestCase
    public func vtableCreatesArenaWrapperForAbstractInterfaceSlot(): Unit {
        let (f, structDef, _) = VirtualWrapperFixture()
        let arena = f.Finish()
        ArenaVTable(arena).CreateWrapperBodiesForDefs(arena.definitions)
        let types = arena.typeArena
        let row = types.ReadDefinition(structDef)
        let table = types.ReadVTable(types.DeclarationIdAt(row.vtables, 0))
        let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(method.implementation != ARENA_INVALID_ID)
        @Expect(types.ReadFunction(method.implementation).defined)
        @Expect(row.methods.len, 2u32)
        let body = arena.GetBody(method.implementation).getOrThrow().Freeze(verify: true)
        @Expect(LoweringKinds(body, LoweringEntry(body)).contains(ExprKindIndex(ExprKind.APPLY)))
    }

    @TestCase
    public func vtableWrapperFollowedByCffiDeclarationsRunsWithoutLegacyBodyProbe(): Unit {
        let (f, _, _) = VirtualWrapperFixture()
        let pkg = f.Finish()
        let before = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg).CreateWrapperBodiesForDefs(pkg.definitions)
        let count = pkg.typeArena.FunctionCount()
        @Assert(count, before + 1)
        let wrapper = pkg.GetBody(before).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(before).name)
        @Assert(LoweringFunctionNamed(pkg.ToWirePackage(), ArenaSymbolName(pkg.typeArena,
            pkg.typeArena.ReadFunction(before).name)).FunctionId(), before)
        @Expect(pkg.wireMetadata.funcs[before].factory != ARENA_INVALID_ID)
        ArenaCFFIFuncWrapper().RunOnPackage(pkg)
        @Expect(ArenaAnnotationChecker(pkg, BasicDiagnosticEngine()).Run(), true)
        @Expect(pkg.typeArena.FunctionCount(), count)
        @Expect(refEq(pkg.GetBody(before).getOrThrow(), wrapper))
        @Expect(pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(before).name), name)
        @Expect(pkg.wireMetadata.funcs.contains(before))
    }

    @TestCase
    public func vtableWrapperFollowedBySetMemRegionSucceedsWithoutBodyProbe(): Unit {
        let (f, _, _) = VirtualWrapperFixture()
        let pkg = f.Finish()
        let id = pkg.typeArena.FunctionCount()
        ArenaVTable(pkg).CreateWrapperBodiesForDefs(pkg.definitions)
        let wrapper = pkg.GetBody(id).getOrThrow()
        let name = pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name)
        @Assert(LoweringFunctionNamed(pkg.ToWirePackage(), ArenaSymbolName(pkg.typeArena,
            pkg.typeArena.ReadFunction(id).name)).FunctionId(), id)
        let extra = pkg.wireMetadata.funcs[id]
        let annotation = pkg.wireMetadata.annotations[extra.annotations.start]
        @Assert(annotation.kind, CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD)
        let completed = try {
            ArenaSetMemRegion().RunOnPackage(pkg)
            true
        } catch (_: Exception) { false }
        @Assert(completed)
        @Expect(pkg.typeArena.FunctionCount(), id + 1)
        @Expect(refEq(pkg.GetBody(id).getOrThrow(), wrapper))
        wrapper.Freeze(verify: true)
        @Expect(pkg.typeArena.ReadString(pkg.typeArena.ReadFunction(id).name), name)
    }

    @TestCase
    public func mutWrapperDispatchesInstantiatedApplyAndTryApplyAndWritesBackFields(): Unit {
        let f = LoweringFixture()
        let any = f.b.Nominal(CustomDefKind.TYPE_CLASS, "std.core", "Any", source: "Any", isClass: false)
        let anyType = f.c.GetClassTy(any, [])
        f.b.SetNominalType(any, anyType)
        f.c.SetAnyDef(f.c.ReadType(anyType).defId)
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN7MutableE", source: "Mutable", isClass: false)
        let ifaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, ifaceType)
        let shape = f.b.Nominal(CustomDefKind.TYPE_STRUCT, f.pkg.name, "_CN5ShapeE")
        let t = f.c.InternGenericType("T", "T")
        f.Generic(shape, t)
        let self = f.c.GetStructTy(shape, [t])
        f.b.SetNominalType(shape, self)
        f.b.Field(shape, "value", t)
        f.Parent(shape, ifaceType)
        let (raw, rawEntry) = f.Define("_CN6updateHv", parameters: [f.c.GetRefTy(ifaceType)])
        f.Method(iface, raw)
        f.MethodName(raw, "update")
        raw.EnableAttr(Attribute.MUT)
        raw.EnableAttr(Attribute.VIRTUAL)
        raw.EnableAttr(Attribute.PUBLIC)
        raw.EnableAttr(Attribute.CONST)
        let replacement = f.Number(rawEntry, 99)
        rawEntry.emit.CreateStoreElementRef(replacement, raw.Param(0), [0, 0], rawEntry.id)
        f.Exit(rawEntry)
        let concrete = f.c.GetRefTy(f.c.GetStructTy(shape, [f.c.GetInt64Ty()]))
        let (host, entry) = f.Define("callInstantiatedMut", parameters: [concrete])
        let call = ArenaCallContext(args: [host.Param(0)], thisType: Some(concrete))
        entry.Apply(f.c.GetUnitTy(), raw, call)
        let group = entry.group
        let success = group.Block()
        let failure = group.Block()
        entry.TryApply(f.c.GetUnitTy(), raw, call, success, failure)
        f.Exit(success)
        f.Exit(failure)
        let (runner, runBlock) = f.Define("observeMutWriteback")
        runner.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        runner.EnableAttr(Attribute.CONST)
        let observed = f.b.Global(f.c.GetRefTy(f.c.GetInt64Ty()), "observed")
        f.InitGlobal(observed, runner)
        let object = runBlock.Allocate(concrete, f.c.TypeArgument(concrete, 0))
        let place = object
        let path = [0u64]
        runBlock.emit.CreateStoreElementRef(f.Number(runBlock, 7), place, path, runBlock.id)
        runBlock.Apply(f.c.GetUnitTy(), raw, args: [place], thisType: Some(concrete))
        let address = runBlock.emit.CreateGetElementRef(f.c.GetRefTy(f.c.GetInt64Ty()), place, path, runBlock.id)
        let loaded = runBlock.Load(f.c.GetInt64Ty(), address)
        runBlock.Store(loaded, observed)
        f.Exit(runBlock)
        let pkg = f.Finish()
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.CreateWrapperBodiesForDefs(pkg.definitions, jobs: 8)
        let types = pkg.typeArena
        let shapeRow = types.ReadDefinition(shape)
        @Assert(shapeRow.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(shapeRow.vtables, 0))
        @Assert(table.methods.len, 1u32)
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        @Expect(types.ReadString(slot.name), "update")
        @Expect(types.ReadString(types.ReadFunction(slot.implementation).name), "@_CVN6updateHv$N5ShapeE$CN7MutableE")
        pass.UpdateFuncCall(jobs: 8)
        let body = LoweringBody(pkg, host).Freeze(verify: true)
        let first = body.ReadBlock(LoweringEntry(body)).firstExpr
        let second = body.ReadLink(first).next
        let wrapper = body.ReadValue(body.Operand(first, 0)).meta
        @Expect(types.ReadString(types.ReadFunction(wrapper).name), "@_CMN6updateHv$N5ShapeE$CN7MutableE")
        @Expect(body.ReadValue(body.Operand(second, 0)).meta, wrapper)
        let wrapped = pkg.GetBody(wrapper).getOrThrow().Freeze(verify: true)
        let root = wrapped.ReadGroup(wrapped.RootGroup())
        let receiver = wrapped.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        let write = wrapped.ReadLink(wrapped.ReadBlock(root.entry).lastExpr).prev
        @Assert(ArenaExprKind(wrapped.ReadExpr(write).kind), ExprKind.STORE_ELEMENT_REF)
        @Expect(wrapped.Operand(write, 1), receiver)
        @Expect(ArenaExprWords(wrapped, write), [0u64])
        let projected = wrapped.ReadValue(wrapped.Operand(write, 0)).defExpr
        @Expect(ArenaExprKind(wrapped.ReadExpr(projected).kind), ExprKind.FIELD)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        ArenaConstEval(diag).RunOnPackage(pkg, ArrayList<BCHIR>())
        let row = pkg.typeArena.ReadGlobal(observed)
        @Assert(row.initializerKind, 1u8)
        @Expect(pkg.typeArena.ReadConstant(row.initializer).bits, 99u64)
    }

    @TestCase
    public func overflowOperatorWrappersKeepInternalLinkageAcrossCR01(): Unit {
        let f = LoweringFixture()
        let iface = f.b.Nominal(CustomDefKind.TYPE_CLASS, f.pkg.name, "_CN7NumericE", source: "Numeric", isClass: false)
        let ifaceType = f.c.GetClassTy(iface, [])
        f.b.SetNominalType(iface, ifaceType)
        let int = f.c.GetInt64Ty()
        let raw = f.b.Declare(f.c.GetFuncTy([f.c.GetRefTy(ifaceType), int], int),
            "_CN3addHll", srcCodeIdentifier: "+", packageName: f.pkg.name)
        f.Method(iface, raw)
        raw.EnableAttr(Attribute.ABSTRACT)
        raw.EnableAttr(Attribute.OPERATOR)
        let ext = f.b.Nominal(CustomDefKind.TYPE_EXTEND, f.pkg.name, "NumericInt64")
        f.b.SetNominalType(ext, int)
        f.Parent(ext, ifaceType)
        raw.EnableAttr(Attribute.PUBLIC)
        let pkg = f.Finish()
        // CR01 permits an extension with only extendedType populated.
        let extId = ext
        var extRow = pkg.typeArena.ReadDefinition(extId)
        extRow.typeId = ARENA_INVALID_ID
        pkg.typeArena.SetDefinition(extId, extRow)
        let pass = ArenaVTable(pkg)
        pass.CreateDeclarationTables(pkg.definitions, 8)
        pass.UpdateOperatorVirFunc()
        let types = pkg.typeArena
        let def = types.ReadDefinition(extId)
        @Assert(def.vtables.len, 1u32)
        let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, 0))
        @Expect(table.parent, ifaceType)
        @Assert(table.methods.len, 3u32)
        let prefixes = ["%", "&", "~"]
        for (i in 0..prefixes.size) {
            let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(i)))
            @Expect(types.ReadString(method.name), prefixes[i] + "+")
            @Expect(types.ReadString(types.ReadFunction(method.implementation).name), "@_CO" + prefixes[i] + "plHll")
            @Assert(method.parent, int)
        }
        let decoded = LoweringRoundTrip(ArenaExportWirePackage(pkg))
        let strategies = HashSet<UInt64>()
        for (body in decoded.functions) {
            let row = decoded.types.ReadFunction(body.FunctionId())
            if (!row.defined || (row.attrBits & ArenaAttr(Attribute.OPERATOR)) == 0) { continue }
            @Expect(row.linkage, UInt8(LinkageToInt(Linkage.LINKONCE_ODR)))
            @Expect((row.attrBits & ArenaAttr(Attribute.INTERNAL)) != 0, true)
            @Expect(row.sourceSignature, ARENA_INVALID_ID)
            let op = body.ReadLink(body.ReadBlock(LoweringEntry(body)).firstExpr).next
            @Expect(ArenaExprKind(body.ReadExpr(op).kind), ExprKind.ADD)
            strategies.add(body.WordAt(body.Payload(op), 0))
        }
        @Expect(strategies.size, 3)
    }
}
