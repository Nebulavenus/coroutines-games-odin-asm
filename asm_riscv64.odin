package coroutine

// ============================================================================
// Low-Level ASM Context Switch Implementation (RISC-V 64 / RV64GC)
// ============================================================================

when ODIN_ARCH == .riscv64 {
    // RISC-V 64 Context Switch (LP64D Standard ABI, 32B inline frame):
    // - Inline: ra (x1), s0 (x8 / fp), s2 (x18, fiber self-ID) + 8B pad (32 bytes, 16-byte aligned)
    // - LLVM prologue/epilogue: s1, s3..s11 and fs0..fs11 preserved via #clobber
    @(private="file")
    _fiber_context_switch_asm :: asm(from_rsp: ^rawptr, to_rsp: rawptr) -> (_from: ^rawptr, _to: rawptr) [
        from_rsp -> _from = %a0,
        to_rsp   -> _to   = %a1,
        #preserve %ra,
        #align_stack,
        #volatile,
        #clobber memory,
        #clobber %t0,
        #clobber %t1,
        #clobber %t2,
        #clobber %t3,
        #clobber %t4,
        #clobber %t5,
        #clobber %t6,
        #clobber %a2,
        #clobber %a3,
        #clobber %a4,
        #clobber %a5,
        #clobber %a6,
        #clobber %a7,
        #clobber %s1,
        #clobber %s3,
        #clobber %s4,
        #clobber %s5,
        #clobber %s6,
        #clobber %s7,
        #clobber %s8,
        #clobber %s9,
        #clobber %s10,
        #clobber %s11,
        #clobber %ft0,
        #clobber %ft1,
        #clobber %ft2,
        #clobber %ft3,
        #clobber %ft4,
        #clobber %ft5,
        #clobber %ft6,
        #clobber %ft7,
        #clobber %ft8,
        #clobber %ft9,
        #clobber %ft10,
        #clobber %ft11,
        #clobber %fa0,
        #clobber %fa1,
        #clobber %fa2,
        #clobber %fa3,
        #clobber %fa4,
        #clobber %fa5,
        #clobber %fa6,
        #clobber %fa7,
        #clobber %fs0,
        #clobber %fs1,
        #clobber %fs2,
        #clobber %fs3,
        #clobber %fs4,
        #clobber %fs5,
        #clobber %fs6,
        #clobber %fs7,
        #clobber %fs8,
        #clobber %fs9,
        #clobber %fs10,
        #clobber %fs11,
    ] {
        // 1. Allocate 32-byte stack frame and capture resume address (.switch_done) into ra
        addi %sp, %sp, -32
        lla %ra, .switch_done

        sd %ra, [%sp + 0]
        sd %s0, [%sp + 8]
        sd %s2, [%sp + 16]

        sd %sp, [_from + 0]
        addi %sp, _to, 0

        ld %s2, [%sp + 16]
        ld %s0, [%sp + 8]
        ld %ra, [%sp + 0]

        addi %sp, %sp, 32
        beq %sp, %zero, .switch_done
        jalr %zero, %ra, 0
    .switch_done:
    }

    fiber_context_switch :: #force_inline proc "contextless" (from_rsp: ^rawptr, to_rsp: rawptr) {
        _, _ = _fiber_context_switch_asm(from_rsp, to_rsp)
    }

    get_s2_reg :: asm() -> (res: rawptr) [ res = %s2 ] {
        addi res, %s2, 0
    }

    get_sp :: asm() -> (sp: rawptr) [
        sp = %a0,
        #volatile,
    ] {
        addi sp, %sp, 0
    }
}
