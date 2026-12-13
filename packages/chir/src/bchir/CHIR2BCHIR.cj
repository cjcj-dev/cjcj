package cjcj::chir.bchir

import std.collection.*
import cjcj::basic.SourceManager as BasicSourceManager

// Shared state for the Arena bytecode writer.
public class CHIR2BCHIR {
    let bchir: BCHIR
    let sourceManager: BasicSourceManager
    let stringMemo = HashMap<String, Int64>()
    let typeMemo = HashMap<Int64, Int64>()
    let fileNameToIndexMemoization = HashMap<String, Int64>()

    public init(bchir: BCHIR, sourceManager: BasicSourceManager) {
        this.bchir = bchir
        this.sourceManager = sourceManager
    }
}
