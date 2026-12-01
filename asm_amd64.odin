package coroutine

// ============================================================================
// Low-Level ASM Context Switch Implementation (AMD64)
// ============================================================================

when ODIN_ARCH == .amd64 {
    when ODIN_OS == .Windows {
        // Windows x64 ABI Context Switch (64B inline frame):
        // - Inline: RIP, RBP, R12 (fiber self-ID), TEB StackBase/StackLimit/DeallocationStack (24B + 8B pad = 32B)
        // - LLVM prologue/epilogue: RBX, RSI, RDI, R13..R15, XMM6..XMM15 preserved via #clobber
        @(private="file")
        _fiber_context_switch_asm :: asm(from_rsp: ^rawptr, to_rsp: rawptr) -> (_from: ^rawptr, _to: rawptr) [
            from_rsp -> _from = %rcx,
            to_rsp   -> _to   = %rdx,
            #preserve %rbp,
            #align_stack,
            #volatile,
            #clobber %rax,
            #clobber %rbx,
            #clobber %rsi,
            #clobber %rdi,
            #clobber %r8,
            #clobber %r9,
            #clobber %r10,
            #clobber %r11,
            #clobber %r13,
            #clobber %r14,
            #clobber %r15,
            #clobber %xmm0,
            #clobber %xmm1,
            #clobber %xmm2,
            #clobber %xmm3,
            #clobber %xmm4,
            #clobber %xmm5,
            #clobber %xmm6,
            #clobber %xmm7,
            #clobber %xmm8,
            #clobber %xmm9,
            #clobber %xmm10,
            #clobber %xmm11,
            #clobber %xmm12,
            #clobber %xmm13,
            #clobber %xmm14,
            #clobber %xmm15,
            #clobber %flags,
            #clobber memory,
        ] {
            lea %rax, [.switch_done]
            push %rax
            push %rbp
            push %r12

            sub %rsp, 32
            mov %rax, [%gs: 0x30]
            mov %r8,  [%rax + 0x08]
            mov %r9,  [%rax + 0x10]
            mov %r10, [%rax + 0x1478]
            mov [%rsp + 0],  %r8
            mov [%rsp + 8],  %r9
            mov [%rsp + 16], %r10

            mov [_from], %rsp
            xchg %rsp, _to

            mov %r8,  [%rsp + 0]
            mov %r9,  [%rsp + 8]
            mov %r10, [%rsp + 16]
            mov [%rax + 0x08],   %r8
            mov [%rax + 0x10],   %r9
            mov [%rax + 0x1478], %r10
            add %rsp, 32

            pop %r12
            pop %rbp

            jz .switch_done
            ret
        .switch_done:
        }
    } else {
        // System V AMD64 ABI Context Switch (Linux / macOS, 32B inline frame):
        // - Inline: RIP, RBP, R12 (fiber self-ID) + 8B pad
        // - LLVM prologue/epilogue: RBX, R13..R15 preserved via #clobber
        @(private="file")
        _fiber_context_switch_asm :: asm(from_rsp: ^rawptr, to_rsp: rawptr) -> (_from: ^rawptr, _to: rawptr) [
            from_rsp -> _from = %rdi,
            to_rsp   -> _to   = %rsi,
            #preserve %rbp,
            #align_stack,
            #volatile,
            #clobber %rax,
            #clobber %rbx,
            #clobber %rcx,
            #clobber %rdx,
            #clobber %r8,
            #clobber %r9,
            #clobber %r10,
            #clobber %r11,
            #clobber %r13,
            #clobber %r14,
            #clobber %r15,
            #clobber %xmm0,
            #clobber %xmm1,
            #clobber %xmm2,
            #clobber %xmm3,
            #clobber %xmm4,
            #clobber %xmm5,
            #clobber %xmm6,
            #clobber %xmm7,
            #clobber %xmm8,
            #clobber %xmm9,
            #clobber %xmm10,
            #clobber %xmm11,
            #clobber %xmm12,
            #clobber %xmm13,
            #clobber %xmm14,
            #clobber %xmm15,
            #clobber %flags,
            #clobber memory,
        ] {
            lea %rax, [.switch_done]
            push %rax
            push %rbp
            push %r12

            mov [_from], %rsp
            mov %rsp, _to

            pop %r12
            pop %rbp

            test %rsp, %rsp
            jz .switch_done
            ret
        .switch_done:
        }
    }

    fiber_context_switch :: #force_inline proc "contextless" (from_rsp: ^rawptr, to_rsp: rawptr) {
        _, _ = _fiber_context_switch_asm(from_rsp, to_rsp)
    }

    get_r12_reg :: asm() -> (res: rawptr) [ res = %r12 ] {
        mov res, %r12
    }

    get_rsp :: asm() -> (sp: rawptr) [
        sp = %rax,
        #volatile,
    ] {
        mov sp, %rsp
    }
}
