package asmsym

public func f(x: Int32): Int32 { x }
@C public func c_target(x: Int32): Int32 { x }
foreign func abs(x: Int32): Int32
public var value: Int32 = 123
public struct Box {
    public static var field: Int32 = 456
}
globalAsm(".globl asm_wrapper", "asm_wrapper:", "jmp {0}", sym f)
globalAsm(".globl asm_c", "asm_c:", "jmp {0}", sym c_target)
globalAsm(".globl asm_foreign", "asm_foreign:", "jmp {0}", sym abs)
globalAsm(".globl asm_global", "asm_global:", "mov eax, dword ptr [rip + {0}]", "ret", sym value)
globalAsm(".globl asm_static", "asm_static:", "mov eax, dword ptr [rip + {0}]", "ret", sym Box.field)
foreign func asm_wrapper(x: Int32): Int32
foreign func asm_c(x: Int32): Int32
foreign func asm_foreign(x: Int32): Int32
foreign func asm_global(): Int32
foreign func asm_static(): Int32
unsafe main() {
    println(asm_wrapper(57))
    println(asm_c(58))
    println(asm_foreign(-59))
    println(asm_global())
    println(asm_static())
}
