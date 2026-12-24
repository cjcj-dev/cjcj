// csr_call(fn, a, b, c): load a known value into each callee-saved register, call
// fn(a, b, c), and record what the registers hold on return.
//
// The frame pointer keeps a valid frame record, because the runtime walks it. The
// stack pointer and x30 have no free choice of value, so their expected values are
// taken at the call. csr_call survives a callee that breaks any of them.
//
// struct csr_state { uint64_t expect[13], actual[13]; }, in the order of csr_names.

#ifdef __APPLE__
#define SYM(x) _##x
#else
#define SYM(x) x
#endif
#define ACTUAL 104

    .text
#if defined(__x86_64__)

    .globl SYM(csr_call)
    .p2align 4
SYM(csr_call):
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq $8, %rsp
    movq %rdi, %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    leaq SYM(csr_state)(%rip), %r10
    movq 0(%r10), %rbx
    movq %rbp, 8(%r10)
    movq 16(%r10), %r12
    movq 24(%r10), %r13
    movq 32(%r10), %r14
    movq 40(%r10), %r15
    movq %rsp, 48(%r10)
    callq *%rax
    leaq SYM(csr_state)(%rip), %r10
    movq %rbx, ACTUAL+0(%r10)
    movq %rbp, ACTUAL+8(%r10)
    movq %r12, ACTUAL+16(%r10)
    movq %r13, ACTUAL+24(%r10)
    movq %r14, ACTUAL+32(%r10)
    movq %r15, ACTUAL+40(%r10)
    movq %rsp, ACTUAL+48(%r10)
    movq 48(%r10), %rsp
    movq 8(%r10), %rbp
    addq $8, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

// Callees that break exactly one register, for --self-check.
#define CLOBBER(name, ...) \
    .globl SYM(csr_break_##name); \
SYM(csr_break_##name): \
    __VA_ARGS__; \
    movq %rdi, %rax; \
    retq
CLOBBER(none, nop)
CLOBBER(rbx, notq %rbx)
CLOBBER(rbp, xorq $16, %rbp)
CLOBBER(r12, notq %r12)
CLOBBER(r13, notq %r13)
CLOBBER(r14, notq %r14)
CLOBBER(r15, notq %r15)
    .globl SYM(csr_break_rsp)
SYM(csr_break_rsp):
    movq %rdi, %rax
    popq %r11
    subq $16, %rsp
    jmpq *%r11

#elif defined(__aarch64__)

    .macro state reg
#ifdef __APPLE__
    adrp \reg, _csr_state@PAGE
    add \reg, \reg, _csr_state@PAGEOFF
#else
    adrp \reg, csr_state
    add \reg, \reg, :lo12:csr_state
#endif
    .endm

    .globl SYM(csr_call)
    .p2align 2
SYM(csr_call):
    .cfi_startproc
    stp x29, x30, [sp, #-96]!
    .cfi_def_cfa_offset 96
    .cfi_offset x29, -96
    .cfi_offset x30, -88
    mov x29, sp
    .cfi_def_cfa_register x29
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    mov x16, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    state x9
    ldp x19, x20, [x9, #0]
    ldp x21, x22, [x9, #16]
    ldp x23, x24, [x9, #32]
    ldp x25, x26, [x9, #48]
    ldp x27, x28, [x9, #64]
    adr x10, 1f
    stp x29, x10, [x9, #80]
    mov x10, sp
    str x10, [x9, #96]
    blr x16
1:
    state x9
    stp x19, x20, [x9, #(ACTUAL+0)]
    stp x21, x22, [x9, #(ACTUAL+16)]
    stp x23, x24, [x9, #(ACTUAL+32)]
    stp x25, x26, [x9, #(ACTUAL+48)]
    stp x27, x28, [x9, #(ACTUAL+64)]
    stp x29, x30, [x9, #(ACTUAL+80)]
    mov x10, sp
    str x10, [x9, #(ACTUAL+96)]
    ldr x10, [x9, #96]
    mov sp, x10
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    .cfi_def_cfa sp, 0
    ret
    .cfi_endproc

    .macro clobber name, insn:vararg
    .globl SYM(csr_break_\name)
SYM(csr_break_\name):
    mov x9, x30
    \insn
    br x9
    .endm
    clobber none, nop
    .irp r, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x30
    clobber \r, mvn \r, \r
    .endr
    clobber x29, eor x29, x29, #16
    clobber sp, sub sp, sp, #16

#else
#error "unsupported architecture"
#endif

#ifdef __ELF__
    .section .note.GNU-stack, "", %progbits
#endif
