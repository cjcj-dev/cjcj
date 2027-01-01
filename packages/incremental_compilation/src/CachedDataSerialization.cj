package cjcj::incremental_compilation

import std.collection.*
import cjcj::ast.*
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset, Offset, Vector}
import cjcj::utils.FileUtil

private func Write(builder: FlatBufferBuilder, decl: MemberDeclCache): FlatBufferOffset {
    let mangle = builder.CreateSharedString(decl.rawMangle)
    let file = builder.CreateSharedString(decl.gvid.file)
    let gvid = CreateGlobalVarIndex(builder, file, decl.gvid.id)
    var memberOffset: FlatBufferOffset = 0u32
    if (!decl.members.isEmpty()) {
        let members = ArrayList<FlatBufferOffset>()
        for (member in decl.members) { members.add(Write(builder, member)) }
        memberOffset = builder.CreateVectorOffsets(members)
    }
    let cgMangle = builder.CreateSharedString(decl.cgMangle)
    return CreateMemberDecl(builder, mangle, decl.sigHash, decl.srcUse, decl.bodyHash, decl.astKind, decl.isGV,
        gvid, memberOffset, cgMangle)
}

private func Write(builder: FlatBufferBuilder, mangle: RawMangledName,
    decl: TopLevelDeclCache): FlatBufferOffset {
    let rawMangle = builder.CreateSharedString(mangle)
    let file = builder.CreateSharedString(decl.gvid.file)
    let gvid = CreateGlobalVarIndex(builder, file, decl.gvid.id)
    var memberOffset: FlatBufferOffset = 0u32
    if (!decl.members.isEmpty()) {
        let members = ArrayList<FlatBufferOffset>()
        for (member in decl.members) {
            if (member.isGV) { members.add(Write(builder, member)) }
        }
        for (member in decl.members) {
            if (!member.isGV) { members.add(Write(builder, member)) }
        }
        memberOffset = builder.CreateVectorOffsets(members)
    }
    var extendsOffset: FlatBufferOffset = 0u32
    if (!decl.extends.isEmpty()) {
        extendsOffset = builder.CreateVectorOfStrings(decl.extends)
    }
    let cgMangle = builder.CreateSharedString(decl.cgMangle)
    return CreateTopDecl(builder, rawMangle, decl.sigHash, decl.srcUse, decl.bodyHash, decl.astKind, decl.isGV,
        decl.instVarHash, decl.virtHash, gvid, memberOffset, extendsOffset, cgMangle)
}

func WriteCachedAST(builder: FlatBufferBuilder, ast: ASTCache,
    order: ArrayList<Decl>): FlatBufferOffset {
    if (ast.isEmpty()) { return 0u32 }
    let result = ArrayList<FlatBufferOffset>()
    for (decl in order) {
        let mangled = if (let Some(mainDecl) <- (decl as MainDecl)) {
            mainDecl.desugarDecl.getOrThrow().rawMangleName
        } else {
            decl.rawMangleName
        }
        result.add(Write(builder, mangled, ast[mangled]))
    }
    return builder.CreateVectorOffsets(result)
}

func WriteImported(builder: FlatBufferBuilder, imports: ASTCache): FlatBufferOffset {
    if (imports.isEmpty()) { return 0u32 }
    let result = ArrayList<FlatBufferOffset>()
    for ((mangle, decl) in imports) { result.add(Write(builder, mangle, decl)) }
    return builder.CreateVectorOffsets(result)
}

private func GetDepRelationAsDecl(declMangle: RawMangledName, dependencies: ArrayList<String>,
    mangledName2DeclMap: RawMangled2DeclMap): Option<(Decl, ArrayList<Decl>)> {
    let source = mangledName2DeclMap.get(declMangle) ?? return None
    let deps = ArrayList<Decl>()
    for (dependency in dependencies) {
        if (let Some(decl) <- mangledName2DeclMap.get(dependency)) { deps.add(decl) }
    }
    return Some((source, deps))
}

func LoadCHIROptInfo(packageInfo: CachedASTFormat_HashedPackage,
    mangledName2DeclMap: RawMangled2DeclMap, cached: CompilationCache): Unit {
    if (let Some(varAndFunc) <- packageInfo.varAndFunc()) {
        for (idx in 0u32..varAndFunc.size()) {
            let declDep = CachedASTFormat_DeclDep(varAndFunc.data,
                (varAndFunc.Get(idx) as Int64).getOrThrow())
            let dependencies = ArrayList<String>()
            if (let Some(dependencyVector) <- declDep.dependency()) {
                for (depIdx in 0u32..dependencyVector.size()) {
                    dependencies.add(CachedStringAt(dependencyVector, depIdx))
                }
                if (let Some(relation) <- GetDepRelationAsDecl(declDep.decl().getOrThrow().str(), dependencies,
                    mangledName2DeclMap)) {
                    cached.varAndFuncDep.add(relation)
                }
            }
        }
    }
    if (let Some(chirOptInfo) <- packageInfo.chirOptInfo()) {
        for (idx in 0u32..chirOptInfo.size()) {
            let effectMap = CachedASTFormat_EffectMap(chirOptInfo.data,
                (chirOptInfo.Get(idx) as Int64).getOrThrow())
            if (let Some(effectedDecls) <- effectMap.effectedDecls()) {
                let srcDecl = effectMap.srcDecl().getOrThrow().str()
                if (!cached.chirOptInfo.contains(srcDecl)) { cached.chirOptInfo[srcDecl] = HashSet<String>() }
                for (effectIdx in 0u32..effectedDecls.size()) {
                    cached.chirOptInfo[srcDecl].add(CachedStringAt(effectedDecls, effectIdx))
                }
            }
        }
    }
}

func LoadDependencyMap(data: Option<Vector<Offset<Any>>>, target: HashMap<RawMangledName, String>): Unit {
    let dependencies = data ?? return ()
    for (idx in 0u32..dependencies.size()) {
        let dependency = CachedASTFormat_VirtualDep(dependencies.data, (dependencies.Get(idx) as Int64).getOrThrow())
        target[dependency.raw().getOrThrow().str()] = dependency.wrapper().getOrThrow().str()
    }
}

func LoadCCOutFunc(packageInfo: CachedASTFormat_HashedPackage, cached: CompilationCache): Unit {
    if (let Some(functions) <- packageInfo.ccOutFuncs()) {
        for (idx in 0u32..functions.size()) {
            cached.ccOutFuncs.add(CachedStringAt(functions, idx))
        }
    }
}

public func WriteCache(pkg: Package, cachedInfo: CompilationCache, order: ArrayList<Decl>, path: String): Bool {
    let writer = HashedASTWriter()
    try {
        writer.SetImportSpecs(pkg)
        writer.SetLambdaCounter(cachedInfo.lambdaCounter)
        writer.SetEnvClassCounter(cachedInfo.envClassCounter)
        writer.SetStringLiteralCounter(cachedInfo.stringLiteralCounter)
        writer.SetCompileArgs(cachedInfo.compileArgs)
        writer.SetVarAndFuncDependency(cachedInfo.varAndFuncDep)
        writer.SetCHIROptInfo(cachedInfo.chirOptInfo)
        writer.SetVirtualFuncDep(cachedInfo.virtualFuncDep)
        writer.SetVarInitDep(cachedInfo.varInitDepMap)
        writer.SetCCOutFuncs(cachedInfo.ccOutFuncs)
        writer.SetSemanticInfo(cachedInfo.semaInfo)
        writer.SetBitcodeFilesName(cachedInfo.bitcodeFilesName)
        writer.WriteAllDecls(cachedInfo.curPkgASTCache, cachedInfo.importedASTCache, order)
        return FileUtil.WriteBufferToASTFile(path,
            writer.AST2FB(pkg.fullPackageName, importHashes: cachedInfo.importHashes))
    } finally {
        writer.close()
    }
}
