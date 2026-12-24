// expect: cannot use local API 'take' when local mode is disabled
import api.*
main(): Int64 { take(Crate()) }
