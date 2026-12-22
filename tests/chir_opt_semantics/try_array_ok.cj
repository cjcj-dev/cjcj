main() { let a = try { [1, 2, 3] } finally {}
 println(a[2]); println(a.size)
 var b = [1, 2, 3]
 try { b = Array<Int64>(1, { _ => throw Exception("x") }) } catch (_: Exception) {}
 println(b[2])
 let c = try { Array<Int64>(4, repeat: 9) } catch (_: Exception) { [5] }
 println(c[0]) }
