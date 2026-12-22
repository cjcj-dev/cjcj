open class A {}
class B <: A {}
func g(a: A): Int64 { 0 }
func g(a: B @local?): Int64 { 1 }
func h(a: A @local?): Int64 { 1 }
func h(a: B): Int64 { 0 }
func k(a: A @local?): Int64 { 1 }
func k(a: B @local?): Int64 { 0 }
main(): Int64 { g(B()) + h(B()) + k(B()) }
