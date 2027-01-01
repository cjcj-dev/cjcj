package cjcj::macro_pkg

import cjcj::ast.{FeatureId, FeaturesDirective, FeaturesSet, PackageSpec}
import cjcj::flatbuffers.FlatBufferOffset
import std.collection.*

extend NodeWriter {
    public func SerializeFeaturesDirective(ftrDirective: Option<FeaturesDirective>): FlatBufferOffset {
        SerializeFeaturesDirective(ftrDirective ?? return 0u32)
    }

    public func SerializeFeaturesDirective(ftrDirective: FeaturesDirective): FlatBufferOffset {
        let ftrNodeBase = SerializeNodeBase(ftrDirective)
        let featuresPos = FlatPosCreateHelper(ftrDirective.featuresPos)
        let annos = FlatVectorCreateHelper(ftrDirective.annotations, { item: Annotation => SerializeAnnotation(item) })
        let featuresSet = SerializeFeaturesSet(ftrDirective.featuresSet)
        return CreateFeaturesDirective(builder, ftrNodeBase, annos, featuresSet, featuresPos)
    }

    public func SerializeFeaturesSet(fSet: Option<FeaturesSet>): FlatBufferOffset {
        SerializeFeaturesSet(fSet ?? return 0u32)
    }

    public func SerializeFeaturesSet(fSet: FeaturesSet): FlatBufferOffset {
        let ftrSetBase = SerializeNodeBase(fSet)
        let lCurlPos = FlatPosCreateHelper(fSet.lCurlPos)
        let items = FlatVectorCreateHelper(fSet.content, { item: FeatureId => SerializeFeatureId(item) })
        let rCurlPos = FlatPosCreateHelper(fSet.rCurlPos)
        let commas = CreatePositionVector(fSet.commaPoses)
        return CreateFeaturesSet(builder, ftrSetBase, lCurlPos, items, commas, rCurlPos)
    }

    public func SerializeFeatureId(ftrId: FeatureId): FlatBufferOffset {
        let nodeBase = SerializeNodeBase(ftrId)
        let idents = ArrayList<String>()
        let poses = ArrayList<Position>()
        for (ident in ftrId.identifiers) {
            idents.add(ident.Val())
            poses.add(ident.Begin())
        }
        let identifiers = builder.CreateVectorOfStrings(idents)
        let identPoses = CreatePositionVector(poses)
        let dotPoses = CreatePositionVector(ftrId.dotPoses)
        return CreateFeatureId(builder, nodeBase, identifiers, identPoses, dotPoses)
    }

    public func SerializePackageSpec(packageSpec: Option<PackageSpec>): FlatBufferOffset {
        SerializePackageSpec(packageSpec ?? return 0u32)
    }

    public func SerializePackageSpec(packageSpec: PackageSpec): FlatBufferOffset {
        let paNodeBase = SerializeNodeBase(packageSpec)
        let macroPos = FlatPosCreateHelper(packageSpec.macroPos)
        let packagePos = FlatPosCreateHelper(packageSpec.packagePos)
        let prefixPaths = builder.CreateVectorOfStrings(packageSpec.prefixPaths)
        let prefixPoses = CreatePositionVector(packageSpec.prefixPoses)
        let prefixDotPoses = CreatePositionVector(packageSpec.prefixDotPoses)
        let packageName = builder.CreateString(packageSpec.packageName.Val())
        let packageNamePos = FlatPosCreateHelper(packageSpec.packageName.Begin())
        let accessible = match (packageSpec.modifier?.modifier) {
            case Some(TokenKind.INTERNAL) => AccessibleKind_ACCESSIBLE_INTERNAL
            case Some(TokenKind.PROTECTED) => AccessibleKind_ACCESSIBLE_PROTECTED
            case _ => AccessibleKind_ACCESSIBLE_PUBLIC
        }
        return CreatePackageSpec(builder, paNodeBase, macroPos, packagePos, prefixPaths, prefixPoses, prefixDotPoses,
            packageName, packageNamePos, accessible, packageSpec.hasMacro, packageSpec.hasDoubleColon)
    }

    public func SerializeImportContent(content: ImportContent): FlatBufferOffset {
        let icNodeBase = SerializeNodeBase(content)
        let kind = match (content.kind) {
            case ImportKind.IMPORT_SINGLE => ImportKind_IMPORT_SINGLE
            case ImportKind.IMPORT_ALIAS => ImportKind_IMPORT_ALIAS
            case ImportKind.IMPORT_ALL => ImportKind_IMPORT_ALL
            case ImportKind.IMPORT_MULTI => ImportKind_IMPORT_MULTI
        }
        let prefixPaths = builder.CreateVectorOfStrings(content.prefixPaths)
        let prefixPoses = CreatePositionVector(content.prefixPoses)
        let prefixDotPoses = CreatePositionVector(content.prefixDotPoses)
        let ident = builder.CreateString(content.identifier.Val())
        let identPos = FlatPosCreateHelper(content.identifier.Begin())
        let asPos = FlatPosCreateHelper(content.asPos)
        let asIdent = builder.CreateString(content.aliasName.Val())
        let asIdentPos = FlatPosCreateHelper(content.aliasName.Begin())
        let leftCurlPos = FlatPosCreateHelper(content.leftCurlPos)
        let items = FlatVectorCreateHelper(content.items, { item: ImportContent => SerializeImportContent(item) })
        let commaPoses = CreatePositionVector(content.commaPoses)
        let rightCurlPos = FlatPosCreateHelper(content.rightCurlPos)
        return CreateImportContent(builder, icNodeBase, kind, prefixPaths, prefixPoses, prefixDotPoses, ident, identPos,
            asPos, asIdent, asIdentPos, leftCurlPos, items, commaPoses, rightCurlPos, content.hasDoubleColon)
    }

    public func SerializeImportSpec(importSpec: Option<ImportSpec>): FlatBufferOffset {
        SerializeImportSpec(importSpec ?? return 0u32)
    }

    public func SerializeImportSpec(importSpec: ImportSpec): FlatBufferOffset {
        let imNodeBase = SerializeNodeBase(importSpec)
        let reExport = match (importSpec.modifier?.modifier) {
            case Some(TokenKind.PUBLIC) => ReExportKind_REEXPORT_PUBLIC
            case Some(TokenKind.PROTECTED) => ReExportKind_REEXPORT_PROTECTED
            case Some(TokenKind.INTERNAL) => ReExportKind_REEXPORT_INTERNAL
            case _ => ReExportKind_REEXPORT_PRIVATE
        }
        let importPos = FlatPosCreateHelper(importSpec.importPos)
        let content = SerializeImportContent(importSpec.content)
        return CreateImportSpec(builder, imNodeBase, reExport, importPos, content)
    }

    public func SerializeFile(file: File): FlatBufferOffset {
        let fNodeBase = SerializeNodeBase(file)
        let fileName = builder.CreateString(file.fileName)
        let filePath = builder.CreateString(file.filePath)
        let feature = SerializeFeaturesDirective(file.feature)
        let packageValue = SerializePackageSpec(file.packageSpec)
        let importsVec = ArrayList<FlatBufferOffset>()
        for (importSpec in file.imports where !importSpec.TestAttr(Attribute.COMPILER_ADD)) {
            importsVec.add(SerializeImportSpec(importSpec))
        }
        let imports = builder.CreateVectorOffsets(importsVec)
        let decls = FlatVectorCreateHelper(file.decls, { declItem: Decl => SerializeDecl(declItem) })
        return CreateFile(builder, fNodeBase, fileName, filePath, packageValue, imports, decls, feature)
    }
}
