package cjcj::chir.bchir

import cjcj::chir.*
import std.collection.*

public class BCHIRException <: Exception {
    public init(message: String) { super(message) }
}

extend BCHIRDefinition {
    // Check the entire header before reading a count. The payload bound proves
    // both the multiplication and the subsequent advance fit in the definition.
    func InstructionSize(pc: Int64, op: OpCode): Int64 {
        if (pc < 0 || pc >= Size() || op == OpCode.INVALID) {
            throw BCHIRException("invalid opcode at ${pc}")
        }
        let remaining = Size() - pc
        let header = match (op) {
            case OpCode.SWITCH | OpCode.SYSCALL => 4i64
            case OpCode.CAPPLY => 3i64
            case _ => 1 + GetOpCodeArgSize(op)
        }
        if (header > remaining) { throw BCHIRException("truncated instruction at ${pc}") }
        let count = match (op) {
            case OpCode.SWITCH | OpCode.SYSCALL => Get(pc + 2)
            case OpCode.CAPPLY | OpCode.GETREF | OpCode.STOREINREF | OpCode.FIELD_TPL => Get(pc + 1)
            case _ => return header
        }
        let stride = if (op == OpCode.SWITCH) { 3i64 } else { 1i64 }
        if (count < 0 || count > (remaining - header) / stride) {
            throw BCHIRException("invalid instruction length at ${pc}")
        }
        return header + count * stride
    }

    // Forward edges must land on instruction boundaries too. FUNC operands
    // are placeholders until linking, while branch offsets are definition-local.
    func InstructionStarts(linked: Bool): Array<Bool> {
        let starts = Array<Bool>(Size(), repeat: false)
        let targets = ArrayList<Int64>()
        var pc = 0i64
        while (pc < Size()) {
            starts[pc] = true
            let op = OpCodeFromIndex(Get(pc))
            let next = pc + InstructionSize(pc, op)
            if (op == OpCode.JUMP || (linked && op == OpCode.FUNC)) {
                targets.add(Get(pc + 1))
            } else if (op == OpCode.BRANCH) {
                targets.add(Get(pc + 1))
                targets.add(Get(pc + 2))
            } else if (op == OpCode.SWITCH) {
                for (i in next - Get(pc + 2) - 1..next) { targets.add(Get(i)) }
            } else if (OpHasExceptionHandler(op)) {
                targets.add(Get(next - 1))
            }
            pc = next
        }
        for (target in targets) {
            if (target < 0 || target >= starts.size || !starts[target]) {
                throw BCHIRException("invalid control target ${target}")
            }
        }
        return starts
    }
}
