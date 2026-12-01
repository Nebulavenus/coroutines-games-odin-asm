package coroutine

// ============================================================================
// Low-Level ASM Context Switch Implementation (ARM64 / AArch64)
// ============================================================================

when ODIN_ARCH == .arm64 {
    // ARM64 Context Switch (AAPCS64 Standard Calling Convention, 32B inline frame):
    // - Inline: FP (x29), LR (x30), x19 (fiber self-ID), x20 (32 bytes, 16-byte aligned)
    // - LLVM prologue/epilogue: x21..x28 and d8..d15 preserved via #clobber %x21..%x28, #clobber %v0..%v31
    // - Non-Darwin/Windows adds #clobber %x18 (caller-saved on Linux AAPCS64; platform-reserved on Darwin/Windows)
    when ODIN_OS == .Darwin || ODIN_OS == .Windows {
        @(private="file")
        _fiber_context_switch_asm :: asm(from_rsp: ^rawptr, to_rsp: rawptr) -> (_from: ^rawptr, _to: rawptr) [
            from_rsp -> _from = %x0,
            to_rsp   -> _to   = %x1,
            #align_stack,
            #volatile,
            #clobber %flags,
            #clobber memory,
            #clobber %x2,
            #clobber %x3,
            #clobber %x4,
            #clobber %x5,
            #clobber %x6,
            #clobber %x7,
            #clobber %x8,
            #clobber %x9,
            #clobber %x10,
            #clobber %x11,
            #clobber %x12,
            #clobber %x13,
            #clobber %x14,
            #clobber %x15,
            #clobber %x16,
            #clobber %x17,
            #clobber %x21,
            #clobber %x22,
            #clobber %x23,
            #clobber %x24,
            #clobber %x25,
            #clobber %x26,
            #clobber %x27,
            #clobber %x28,
            #clobber %x30,
            #clobber %v0,
            #clobber %v1,
            #clobber %v2,
            #clobber %v3,
            #clobber %v4,
            #clobber %v5,
            #clobber %v6,
            #clobber %v7,
            #clobber %v8,
            #clobber %v9,
            #clobber %v10,
            #clobber %v11,
            #clobber %v12,
            #clobber %v13,
            #clobber %v14,
            #clobber %v15,
            #clobber %v16,
            #clobber %v17,
            #clobber %v18,
            #clobber %v19,
            #clobber %v20,
            #clobber %v21,
            #clobber %v22,
            #clobber %v23,
            #clobber %v24,
            #clobber %v25,
            #clobber %v26,
            #clobber %v27,
            #clobber %v28,
            #clobber %v29,
            #clobber %v30,
            #clobber %v31,
        ] {
            adr %x30, .switch_done
            stp %x29, %x30, #pre [%sp - 32]
            stp %x19, %x20, [%sp + 16]

            mov %x2, %sp
            str %x2, [_from]
            mov %sp, _to

            ldp %x19, %x20, [%sp + 16]
            ldp %x29, %x30, #post [%sp + 32]
            cbz %x2, .switch_done
            ret
        .switch_done:
        }
    } else {
        @(private="file")
        _fiber_context_switch_asm :: asm(from_rsp: ^rawptr, to_rsp: rawptr) -> (_from: ^rawptr, _to: rawptr) [
            from_rsp -> _from = %x0,
            to_rsp   -> _to   = %x1,
            #align_stack,
            #volatile,
            #clobber %flags,
            #clobber memory,
            #clobber %x2,
            #clobber %x3,
            #clobber %x4,
            #clobber %x5,
            #clobber %x6,
            #clobber %x7,
            #clobber %x8,
            #clobber %x9,
            #clobber %x10,
            #clobber %x11,
            #clobber %x12,
            #clobber %x13,
            #clobber %x14,
            #clobber %x15,
            #clobber %x16,
            #clobber %x17,
            #clobber %x18,
            #clobber %x21,
            #clobber %x22,
            #clobber %x23,
            #clobber %x24,
            #clobber %x25,
            #clobber %x26,
            #clobber %x27,
            #clobber %x28,
            #clobber %x30,
            #clobber %v0,
            #clobber %v1,
            #clobber %v2,
            #clobber %v3,
            #clobber %v4,
            #clobber %v5,
            #clobber %v6,
            #clobber %v7,
            #clobber %v8,
            #clobber %v9,
            #clobber %v10,
            #clobber %v11,
            #clobber %v12,
            #clobber %v13,
            #clobber %v14,
            #clobber %v15,
            #clobber %v16,
            #clobber %v17,
            #clobber %v18,
            #clobber %v19,
            #clobber %v20,
            #clobber %v21,
            #clobber %v22,
            #clobber %v23,
            #clobber %v24,
            #clobber %v25,
            #clobber %v26,
            #clobber %v27,
            #clobber %v28,
            #clobber %v29,
            #clobber %v30,
            #clobber %v31,
        ] {
            adr %x30, .switch_done
            stp %x29, %x30, #pre [%sp - 32]
            stp %x19, %x20, [%sp + 16]

            mov %x2, %sp
            str %x2, [_from]
            mov %sp, _to

            ldp %x19, %x20, [%sp + 16]
            ldp %x29, %x30, #post [%sp + 32]
            cbz %x2, .switch_done
            ret
        .switch_done:
        }
    }

    fiber_context_switch :: #force_inline proc "contextless" (from_rsp: ^rawptr, to_rsp: rawptr) {
        _, _ = _fiber_context_switch_asm(from_rsp, to_rsp)
    }

    get_x19_reg :: asm() -> (res: rawptr) [ res = %x19 ] {
        mov res, %x19
    }

    get_sp :: asm() -> (sp: rawptr) [
        sp = %x0,
        #volatile,
    ] {
        mov sp, %sp
    }
}
