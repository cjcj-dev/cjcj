package cjcj::frontend

import cjcj::ast.{ASTKind, ASTKindName, Attribute, Decl, File, GetImportedItemFullName, ImportSpec, Node, Package,
    PackageSpec, PrintNode, Symbol}
import cjcj::basic.{PrintIndent, PrintIndentOnly, PrintNoSplit, Println}
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK}
import std.collection.*

private let ONE_INDENT: UInt64 = 1u64
private let TWO_INDENT: UInt64 = 2u64
private let THREE_INDENT: UInt64 = 3u64
private let FOUR_INDENT: UInt64 = 4u64
private let FIVE_INDENT: UInt64 = 5u64

private func PrintIndentNoSplitNoEndl(indent: UInt64, value: String): Unit {
    PrintIndentOnly(indent)
    PrintNoSplit(value)
}

private func PrintIndentNoSplit(indent: UInt64, value: String): Unit {
    PrintIndentNoSplitNoEndl(indent, value)
    Println()
}

private func PrintPackage(symbol: Symbol): Unit {
    PrintIndent(TWO_INDENT, "{")
    PrintIndentNoSplit(THREE_INDENT, "\"name\": \"" + symbol.name + "\",")
    PrintIndent(THREE_INDENT, "\"files\": [")
    CJC_NULLPTR_CHECK(symbol.node)
    let node = symbol.node.getOrThrow()
    CJC_ASSERT(node.astKind == ASTKind.PACKAGE)
    let pkg = (node as Package).getOrThrow()
    for ((index, file) in pkg.files.iterator().enumerate()) {
        if (index > 0) { Println(value: ",") }
        PrintIndentNoSplitNoEndl(FOUR_INDENT, "\"" + file.filePath + "\"")
    }
    Println()
    PrintIndent(THREE_INDENT, "]")
    PrintIndentNoSplitNoEndl(TWO_INDENT, "}")
}

private func PrintPackages(packages: ArrayList<Symbol>): Unit {
    if (packages.isEmpty()) {
        return
    }
    let packageNames = HashSet<String>()
    for (symbol in packages) {
        if (packageNames.contains(symbol.name)) { continue }
        if (!packageNames.isEmpty()) { Println(value: ",") }
        packageNames.add(symbol.name)
        PrintPackage(symbol)
    }
    Println()
}

private func PrintPosition(indent: UInt64, pos: Position, name: String, hasComma: Bool): Unit {
    PrintIndentNoSplit(indent, "\"" + name + "\": {")
    PrintIndentNoSplit(indent + ONE_INDENT, "\"line\": " + pos.line.toString() + ",")
    PrintIndent(indent + ONE_INDENT, "\"column\":" + pos.column.toString())
    PrintIndentNoSplit(indent, "}" + if (hasComma) { "," } else { "" })
}

private func PrintPackageSpecPart(packageSpec: PackageSpec): Unit {
    PrintIndentNoSplit(FIVE_INDENT, "\"packageName\": \"" + packageSpec.packageName.Val() + "\",")
    PrintPosition(FIVE_INDENT, packageSpec.macroPos, "macroPos", true)
    PrintPosition(FIVE_INDENT, packageSpec.packagePos, "packagePos", true)
    PrintPosition(FIVE_INDENT, packageSpec.packageName.Begin(), "packageNamePos", true)
}

private func PrintImportSpecPart(importSpec: ImportSpec): Unit {
    PrintPosition(FIVE_INDENT, importSpec.importPos, "importPos", true)
    PrintIndentNoSplit(FIVE_INDENT, "\"packageName\": \"" + GetImportedItemFullName(importSpec.content) + "\",")
    PrintPosition(FIVE_INDENT, importSpec.content.begin, "packageNamePos", true)
    if (importSpec.IsImportAlias()) {
        PrintPosition(FIVE_INDENT, importSpec.content.asPos, "asPos", true)
        PrintIndentNoSplit(FIVE_INDENT, "\"asIdentifier\": \"" + importSpec.content.aliasName.Val() + "\",")
        PrintPosition(FIVE_INDENT, importSpec.content.aliasName.Begin(), "asIdentifierPos", true)
    }
}

private func PrintDeclPart(decl: Decl): Unit {
    PrintIndentNoSplit(FIVE_INDENT, "\"identifier\": \"" + decl.identifier.Val() + "\",")
    PrintPosition(FIVE_INDENT, decl.identifier.Begin(), "identifierPos", true)
}

private func PrintNode(node: Node): Unit {
    if (node.TestAttr(Attribute.COMPILER_ADD)) {
        return
    }
    PrintIndent(FOUR_INDENT, "{")
    PrintIndentNoSplit(FIVE_INDENT, "\"astKind\": \"" + ASTKindName(node.astKind) + "\",")
    let symbolName = if (let Some(symbol) <- node.symbol) { symbol.name } else { "" }
    PrintIndentNoSplit(FIVE_INDENT, "\"name\": \"" + symbolName + "\",")
    match (node) {
        case spec: PackageSpec => PrintPackageSpecPart(spec)
        case spec: ImportSpec => PrintImportSpecPart(spec)
        case decl: Decl => PrintDeclPart(decl)
        case _ => ()
    }
    PrintPosition(FIVE_INDENT, node.begin, "begin", true)
    PrintPosition(FIVE_INDENT, node.end, "end", false)
    PrintIndentNoSplitNoEndl(FOUR_INDENT, "}")
}

private func PrintFile(file: File, nodes: ArrayList<Node>): Unit {
    PrintIndent(TWO_INDENT, "{")
    PrintIndentNoSplit(THREE_INDENT, "\"path\": \"" + file.filePath + "\",")
    PrintIndentNoSplit(THREE_INDENT, "\"symbols\": [")
    if (!nodes.isEmpty()) {
        for ((index, node) in nodes.iterator().enumerate()) {
            if (index > 0) { Println(value: ",") }
            PrintNode(node)
        }
        Println()
    }
    PrintIndentNoSplit(THREE_INDENT, "]")
    PrintIndentNoSplitNoEndl(TWO_INDENT, "}")
}

private func PrintFiles(file2nodesMap: HashMap<Node, ArrayList<Node>>): Unit {
    if (file2nodesMap.isEmpty()) {
        return
    }
    var emitted: Int64 = 0
    for ((fileKey, nodes) in file2nodesMap) {
        if (emitted > 0) {
            Println(value: ",")
        }
        PrintFile((fileKey as File).getOrThrow(), nodes)
        emitted++
    }
    Println()
}

private func AddFileSpecs(file: File, symbol: Symbol, nodes: ArrayList<Node>): Unit {
    if (let Some(nodeSymbol) <- file.symbol && refEq(symbol, nodeSymbol)) { return }
    if (let Some(packageSpec) <- file.packageSpec) { nodes.add(packageSpec) }
    for (spec in file.imports where spec.importPos.line != 0) {
        nodes.add(spec)
    }
}

private func NodesForFile(files: HashMap<Node, ArrayList<Node>>, file: File): ArrayList<Node> {
    if (let Some(nodes) <- files.get(file)) { return nodes }
    let nodes = ArrayList<Node>()
    files.add(file, nodes)
    nodes
}

public func PrintSymbolTable(ci: CompilerInstance): Unit {
    let packages = ArrayList<Symbol>()
    let file2nodesMap = HashMap<Node, ArrayList<Node>>()
    for (srcPkg in ci.GetSourcePackages()) {
        let ctxOpt = ci.GetASTContextByPackage(srcPkg)
        CJC_NULLPTR_CHECK(ctxOpt)
        let ctx = ctxOpt.getOrThrow()
        var currentNodes: Option<ArrayList<Node>> = None
        for (symbol in ctx.symbolTable) {
            CJC_NULLPTR_CHECK(symbol.node)
            let node = symbol.node.getOrThrow()
            if (node.TestAttr(Attribute.COMPILER_ADD)) { continue }
            match (node) {
                case _: Package => packages.add(symbol)
                case file: File =>
                    let nodes = NodesForFile(file2nodesMap, file)
                    currentNodes = Some(nodes)
                    nodes.add(file)
                    AddFileSpecs(file, symbol, nodes)
                case _ =>
                    CJC_NULLPTR_CHECK(currentNodes)
                    currentNodes.getOrThrow().add(node)
            }
        }
    }
    Println(value: "{")
    PrintIndent(ONE_INDENT, "\"packages\": [")
    PrintPackages(packages)
    PrintIndent(ONE_INDENT, "],")
    PrintIndent(ONE_INDENT, "\"files\": [")
    PrintFiles(file2nodesMap)
    PrintIndent(ONE_INDENT, "]")
    Println(value: "}")
}
