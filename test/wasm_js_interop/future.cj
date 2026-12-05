package future_test
@JSExport public func later(n: Int32): Future<Int32> {
    spawn { n + 1 }
}
@JSExport public func laterText(value: String): Future<String> { spawn { value } }
@JSExport public func laterBytes(value: Array<Byte>): Future<Array<Byte>> { spawn { value } }
@JSExport public func laterOption(value: Option<Int32>): Future<Option<Int32>> { spawn { value } }
