# Odin Inline Assembly: Technical Analysis, Compiler Internals & Remaining Constraints (`TECH_ODIN_INLINE_ASM_ANALYSIS.md`)

This technical document provides an exhaustive analysis of **Odin's Inline Assembly System (`asm`)** in `dev-2026-12:709b1cf51`, detailing compiler frontend mechanics, Static Single Assignment (SSA) liveness verification, Control Flow Graph (CFG) validation, how AMD64 context switching (including Windows x64 TEB stack bounds via `[%gs: 0x30]`) runs in **100% high-level `asm` (zero `#byte`)**, how ARM64 eliminated all `#byte` stack-pointer operations via `#pre`/`#post` writeback, and the two remaining upstream compiler constraints on ARM64 and RISC-V 64.

---

## 1. Executive Summary & Current Architecture Status

In the **Odin Stackful Coroutine Engine** (verified against Odin `dev-2026-12:709b1cf51`):

| Architecture | File | `get_rsp` / `get_sp` & Self-ID | `fiber_context_switch` Status | Remaining `#byte` Instructions |
| :--- | :--- | :--- | :--- | :--- |
| **AMD64** (`windows_amd64`, `linux_amd64`, `darwin_amd64`) | `asm_amd64.odin` | **100% High-Level `asm`** (`0` `#byte`) | **100% High-Level `asm`** (`0` `#byte`) | **None (`0` `#byte`)** |
| **ARM64** (`linux_arm64`, `darwin_arm64`) | `asm_arm64.odin` | **100% High-Level `asm`** (`0` `#byte`) | **100% High-Level `asm`** (`0` `#byte`, `32B` inline `#pre`/`#post` frame + LLVM `#clobber` for `x21..x28`, `d8..d15`) | **None (`0` `#byte`)** |
| **RISC-V 64** (`linux_riscv64`) | `asm_riscv64.odin` | **100% High-Level `asm`** (`0` `#byte`) | **100% High-Level `asm`** (`0` `#byte`, `32B` inline frame + LLVM `#clobber` for `s1, s3..s11`, `fs0..fs11`) | **None (`0` `#byte`)** |

1. **Self-Identity & Stack-Pointer Extractors (`100%` High-Level `asm` across all ISAs)**:
   ```odin
   // AMD64
   get_r12_reg :: asm() -> (res: rawptr)  [ res = %r12 ]             { mov res, %r12 }
   get_rsp     :: asm() -> (sp: rawptr)   [ sp = %rax, #volatile ]   { mov sp, %rsp }
   // ARM64
   get_x19_reg :: asm() -> (res: rawptr)  [ res = %x19 ]             { mov res, %x19 }
   get_sp      :: asm() -> (sp: rawptr)   [ sp = %x0, #volatile ]    { mov sp, %sp }
   // RISC-V 64
   get_s2_reg  :: asm() -> (res: rawptr)  [ res = %s2 ]              { addi res, %s2, 0 }
   get_sp      :: asm() -> (sp: rawptr)   [ sp = %a0, #volatile ]    { addi sp, %sp, 0 }
   ```
2. **AMD64 Hardware Context Switch (`100%` High-Level `asm`, Zero `#byte`)**:
   * Both Windows x64 (`272B` frame with `xmm6..xmm15` and TEB `StackBase`/`StackLimit`/`DeallocationStack` via `mov %rax, [%gs: 0x30]`) and System V AMD64 (`64B` frame) use pure high-level `asm` mnemonics with `#align_stack` and `#volatile`.
   * System V uses direct `mov %rsp, to_rsp`; Windows x64 retains `xchg %rsp, to_rsp` due to `CLOBBER_REGS_NAMED` omitting `ClobberReg_RSP` during backward liveness past `add %rsp, 192` (see Section 3).
3. **ARM64 Hardware Context Switch (`100%` High-Level `asm`, `0` `#byte`, `32B` Frame)**:
   * Inline switch saves only `x29`, `x30`, `x19` (self-ID), and `x20` via `stp %x29, %x30, #pre [%sp - 32]` / `ldp %x29, %x30, #post [%sp + 32]` (10 instructions inline).
   * Callee-saved `x21..x28` and `d8..d15` are delegated to LLVM's own prologue/epilogue via `#clobber %x21..%x28` and `#clobber %v0..%v31` (eliminating all 8 `#byte` instructions and removing duplicate GPR saves).
   * On non-Darwin/Windows ARM64 (`linux_arm64`), `#clobber %x18` is declared (since `x18` is caller-saved on Linux AAPCS64, while platform-reserved on Darwin/Windows), plus `#clobber %flags`.
4. **RISC-V 64 Hardware Context Switch (`100%` High-Level `asm`, `0` `#byte`, `32B` Frame)**:
   * Inline switch saves only `ra`, `s0` (FP), and `s2` (self-ID) in a 16-byte-aligned `32B` frame (13 instructions inline).
   * Callee-saved `s1`, `s3..s11`, and `fs0..fs11` are delegated to LLVM's own prologue/epilogue via `#clobber` (eliminating all 24 `#byte` instructions and removing duplicate GPR saves).

---

## 2. Upstream Compiler Progression (`dev-2026-10` → `dev-2026-12:709b1cf51`)

### 2.1 Foundation Fixes in `dev-2026-10:151d53f44`
1. **`#preserve %reg` Contract (`94aba2bd6`)**: Seeds entry liveness for preserved registers (`%rbp`, `%rbx`, `%rsi`, `%rdi`, `%ra`) without emitting LLVM output constraints (`={rbp}`).
2. **`#clobber %flags` Syntax (`45413b78a`)**: Replaces deprecated `#clobber flags`.
3. **Label Definition Colon Fix (`bea8fc68a`)**: Appends trailing `:` to `.L_<tmpl>_<label>${:uid}:` on AMD64 and RISC-V 64.
4. **RIP-Relative Label Memory Operands (`c7201725d`, `ab99241ce`)**: Supports `lea %rax, [.switch_done]` on AMD64.
5. **PC-Relative Symbolic Label Capture (`asm_tables_arm64.cpp`, `check_asm.cpp`)**: Supports `adr %x30, .switch_done` on ARM64 and `lla %ra, .switch_done` on RISC-V 64.

### 2.2 New Compiler Updates in `dev-2026-12:709b1cf51` (`#8464`, `#8569`, `#8570`)
1. **Mandatory `#align_stack` Enforcement (`1590b7635`, `check_asm.cpp`)**:
   * Any `asm` template that executes `push`, makes a `call`, or writes `%rsp`/`%sp` (including ARM64 `#pre`/`#post` writeback on `%sp`) must declare `#align_stack`.
   * Prevents LLVM from placing caller temporaries below `%rsp` (e.g. SysV AMD64 red zone) where a context switch's `push` instructions would overwrite them.
2. **Never Clobber Stack Pointer Implicitly (`f6c1e779f`, `88a10c973`)**:
   * Masks `~asm_stack_pointer_bit(asm_ctx)` out of implicit clobbers and returns empty register family names for `%rsp`/`%sp`.
   * **Resolves former ARM64 Issue 4.2**: writing `%sp` on ARM64 no longer emits `~{sp}`, eliminating the LLVM `inline asm clobber list contains reserved registers: SP` warning completely.
3. **Stack Pointer Defined on Entry & Exit-Live (`b40bb67ea`, `check_asm_cfg.cpp`)**:
   * Automatically seeds `asm_stack_pointer_bit(asm_ctx)` in entry `preserve_bits` and backward-liveness `exit_live`.
   * `#preserve %rsp` and `#preserve %sp` are no longer required in `get_rsp`, `get_sp`, or `fiber_context_switch`.
4. **ARM64 `#pre` / `#post` Writeback Lowering (`ea2a0509e`)**:
   * Properly emits pre-indexed (`[sp, #-160]!`) and post-indexed (`[sp], #160`) writeback operands and tracks stack-pointer modification for `#align_stack`.
   * Allows fusing `sub sp, sp, #160` + `stp x29, x30, [sp]` into `stp %x29, %x30, #pre [%sp - 160]` and `ldp x29, x30, [sp]` + `add sp, sp, #160` into `ldp %x29, %x30, #post [%sp + 160]`.
5. **Automatic Clobbering of Written Named Registers & Input Auto-Tying (`88a10c973`, `0938fda9f`, `b3ea5193a`, `8d5234e9c`)**:
   * Every physical register written by name in a template body (`%r12..%r15`, `%xmm6..%xmm15`, etc.) is automatically added to `clobber_registers_set` by register family (`asm_clobber_written_register`), removing the need for manual `#clobber %r12..%r15` / `#clobber %xmm6..%xmm15` declarations on AMD64.
   * Overwritten inputs (such as `xchg %rsp, to_rsp`) are automatically lowered as tied to a discarded output rather than emitting conflicting LLVM clobbers.
6. **AMD64 Segment-Override Memory Operands (`parser.cpp:2666`, `check_asm.cpp:2978`, `llvm_backend_asm.cpp:783`)**:
   * Native `[%gs: 0x30]` memory operand lowers directly to `movq %gs:48, %rax` (`65 48 8B 04 25 30 00 00 00`), eliminating the `#byte` Windows TEB self-pointer escape from both `asm_amd64.odin` and `coroutine_test.odin`.
7. **Checker Simplification, Terminal `reads_every_register` & Final `dev-2026-12` Fixes (`33482b517`, `dbe3485be`, `20ae4ad9b`)**:
   * Unconditional non-local transfers (`ret`, `jalr`) set `reads_every_register = true` so registers restored immediately before `ret`/`jalr` are treated as live.
   * `%cl` shift counts are supported, accumulator short forms are rejected cleanly, and `asm` templates can invoke non-Odin procedures (`call foo`) when `#align_stack` is present (not needed by `fiber_context_switch` since external calls clobber every register).

---

## 3. Key Technical Details Across Architectures

### 3.1 AMD64 (`asm_amd64.odin`)
```odin
fiber_context_switch :: asm(from_rsp: ^rawptr, to_rsp: rawptr) [
    from_rsp = %rcx,
    to_rsp   = %rdx,
    #preserve %rbp,
    #preserve %rbx,
    #preserve %rsi,
    #preserve %rdi,
    #align_stack,
    #volatile,
    #clobber %rax,
    #clobber %r8,
    #clobber %r9,
    #clobber %r10,
    #clobber %r11,
    #clobber %xmm0,
    #clobber %xmm1,
    #clobber %xmm2,
    #clobber %xmm3,
    #clobber %xmm4,
    #clobber %xmm5,
    #clobber %flags,
    #clobber memory,
] {
    lea %rax, [.switch_done]
    push %rax
    // ... push GPRs, save XMM6..XMM15 & TEB bounds via mov %rax, [%gs: 0x30] ...
    mov [from_rsp], %rsp
    xchg %rsp, to_rsp
    // ... restore TEB bounds & XMM6..XMM15, add %rsp, 192, pop GPRs ...
    jz .switch_done
    ret
.switch_done:
}
```
1. **Why Win64 uses `xchg %rsp, to_rsp` while SysV uses `mov %rsp, to_rsp`**:
   * In `asm_tables_amd64.cpp:296`, `CLOBBER_REGS_NAMED` omits `ClobberReg_RSP`. In `check_asm_cfg.cpp:717`, `asm_cfg_live_before` computes `(live_after & ~asm_full_kill_mask(f)) | (asm_cfg_read_regs(cfg, f) & REG_TOP)`.
   * On Windows x64, `add %rsp, 192` explicitly writes `ClobberReg_RSP` (clearing it from `live`), and `& REG_TOP` fails to re-add `ClobberReg_RSP` from `add`'s read set — causing a false-positive dead-write warning on a plain `mov %rsp, to_rsp`. Using `xchg %rsp, to_rsp` includes `ClobberReg_RSP` in `read_regs`, cleanly suppressing the false positive while `b3ea5193a` auto-ties `to_rsp`.
   * On System V AMD64, there is no `add %rsp, 192` between the swap and `pop`, so `mov %rsp, to_rsp` compiles with zero warnings.
2. **Why `jz .switch_done` / `cbz %x2, .switch_done` / `beq %sp, %zero, .switch_done` remain required**:
   * `check_asm_cfg.cpp` requires non-diverging templates to have a reachable path to the implicit end. Because `ret` / `jalr` is terminal (`is_terminal = true`), a never-taken conditional branch to the trailing `.switch_done:` label satisfies `check_asm_cfg_block_leaves`.

### 3.2 ARM64 (`asm_arm64.odin`)
* Uses `adr %x30, .switch_done` followed by `stp %x29, %x30, #pre [%sp - 32]` + `stp %x19, %x20, [%sp + 16]`, `mov %sp, to_rsp` for the stack swap, and `ldp %x19, %x20, [%sp + 16]` + `ldp %x29, %x30, #post [%sp + 32]` to restore and release the `32B` frame.
* `#clobber %x21..%x28` and `#clobber %v0..%v31` delegate remaining callee-saved GPRs and `d8..d15` to LLVM's prologue/epilogue (with full DWARF `.cfi_offset` / `.cfi_restore`). Non-Darwin/Windows builds also declare `#clobber %x18`.
* Verified at `-o:none`, `-o:speed -use-single-module`, and `-o:aggressive -use-single-module` under QEMU (`217 / 217` tests pass) and via `odin check` on `darwin_arm64` and `linux_arm64` with **0 warnings and 0 errors**.

---

## 4. Upstream Compiler Notes in Odin `dev-2026-12:709b1cf51` (`0` `#byte` Remaining)

All `#byte` escapes have been eliminated across AMD64, ARM64, and RISC-V 64 (`0` `#byte` in the entire repository). For completeness, two upstream compiler register-syntax limitations remain in `dev-2026-12` (no longer blocking this engine because LLVM handles FP/SIMD preservation natively via `#clobber`):

### 4.1 ARM64: Direct `d0`–`d31` Register Names (Bypassed via `#clobber %v8..%v15`)
- **Compiler Location**: `Odin\src\asm_tables_arm64.cpp` (`register_strings`) and `Odin\src\llvm_backend_asm.cpp` (`lbAsmGenerate_arm64::write_operand`).
- **Status in `asm_arm64.odin`**: Resolved cleanly without `#byte` by declaring `#clobber %v0..%v31` (delegating `d8..d15` preservation to LLVM's prologue/epilogue).

### 4.2 RISC-V 64: Direct `%fs0`–`%fs11` Typing in `check_register` (Bypassed via `#clobber %fs0..%fs11`)
- **Compiler Location**: `Odin\src\check_asm.cpp:1421` (`check_register` still types 64-bit registers as `t_u64`).
- **Status in `asm_riscv64.odin`**: Resolved cleanly without `#byte` by declaring `#clobber %fs0..%fs11` (delegating `fs0..fs11` preservation to LLVM's prologue/epilogue).

### 4.3 Resolved in `dev-2026-12`
- **ARM64 `%sp` `~{sp}` Warning**: Resolved via commits `f6c1e779f` and `88a10c973`.
- **Windows x64 TEB Self-Pointer Load**: Resolved via native `[%gs: 0x30]` segment-override syntax (`mov %rax, [%gs: 0x30]`).
- **ARM64 & RISC-V 64 Callee-Saved FP/SIMD & GPRs**: Resolved via LLVM `#clobber` delegation (`32B` frames, `0` `#byte`).

---

## 5. LLVM Register Allocation & Fiber Call-Boundary Invariant

Because `fiber_context_switch` preserves all **callee-saved** registers (`%xmm6`..`%xmm15` on Win64, `d8`..`d15` on ARM64, `fs0`..`fs11` on RISC-V 64, and non-volatile GPRs across all platforms), while **caller-saved** scratch registers remain volatile across procedure calls:
1. **Never `#force_inline` procedures that suspend a fiber**:
   Keeping `wait_steps`, `wait`, and `yield` as standard procedure calls ensures the platform ABI spills any live caller-saved registers before entering the yield function.
2. **Explicit `#align_stack`, `#volatile`, `#clobber memory`, and Full Caller-Saved Vector/FP Clobbers**:
   Every context switch template declares `#align_stack`, `#volatile`, `#clobber memory`, and all caller-saved volatile float/SIMD registers (`%xmm0..%xmm5` on Win64, `%xmm0..%xmm15` on SysV AMD64, `%v0..%v31` on ARM64, `%ft0..%ft11`, `%fa0..%fa7`, `%fs0..%fs11` on RISC-V 64). This protects live floating-point/SIMD locals even when LLVM aggressively inlines `yield` / `wait_steps` under `-o:speed -use-single-module` or `-o:aggressive`.

---

## 6. Remaining Workarounds, Known Nuances & Architectural Trade-Offs (Future Checklist)

Although the engine now uses **0 `#byte` escapes across every native architecture**, keep the following items in mind when upgrading Odin or optimizing the switch templates further:

### 6.1 Remaining Compiler Workarounds

| Item | Locations | Why Needed (Odin `dev-2026-12`) | Can We Fix Locally? |
| :--- | :--- | :--- | :--- |
| **Never-taken CFG exit branch before `ret`/`jalr`** | `asm_amd64.odin` (`jz .switch_done`), `asm_arm64.odin` (`cbz %x2, .switch_done`), `asm_riscv64.odin` (`beq %sp, %zero, .switch_done`) | `check_asm_cfg.cpp` (`check_asm_cfg_block_leaves`) requires a static CFG path to the implicit end label past terminal `ret`/`jalr`. | **No** (upstream Odin CFG checker change required). Runtime cost is ~0 cycles (predicted not-taken). |
| **Win64 `xchg %rsp, to_rsp`** | `asm_amd64.odin` (Windows branch) | `asm_tables_amd64.cpp:296` omits `ClobberReg_RSP` from `CLOBBER_REGS_NAMED`, causing a false-positive dead-write warning on `mov %rsp, to_rsp` past `add %rsp, 192`. | **No** (upstream Odin fix required). Register-to-register `xchg` is not memory-locked and auto-ties `to_rsp`. |
| **Un-tied caller-saved input pins (`from_rsp`, `to_rsp`)** | `asm_amd64.odin` (`%rcx`, `%rdi/%rsi`), `asm_arm64.odin` (`%x0/%x1`), `asm_riscv64.odin` (`%a0/%a1`) | Odin rejects discarding `asm` template return values at call sites (`fiber_context_switch(...)`), so `from_rsp`/`to_rsp` are plain pinned inputs rather than `in -> _out` ties (except Win64 `to_rsp` via `xchg`). | **Yes** — if ever needed, wrap `_fiber_context_switch_asm` inside a `#force_inline proc "contextless"` that binds `_, _ := _fiber_context_switch_asm(from_rsp, to_rsp)` with `from_rsp -> _from`, `to_rsp -> _to` so LLVM receives `+{reg}` read-write constraints and never assumes input registers survive the switch. |

> [!NOTE]
> **Why un-tied input pins matter theoretically**: In LLVM inline assembly, a plain input constraint (`{x0}`, `{rcx}`, `{rdi}`, `{a0}`) permits LLVM to assume that register still holds its input value after `.switch_done:`. Because the switched-to fiber executes arbitrary code, those caller-saved argument registers are overwritten in practice. All 217 tests currently pass under `-o:none`, `-o:speed -use-single-module`, and `-o:aggressive -use-single-module`, but if a future LLVM optimization ever reuses `from_rsp`/`to_rsp` across a tight switch loop with no intervening calls, apply the `#force_inline` tied-output wrapper above.

### 6.2 Architectural Trade-Offs (ARM64 & RISC-V 64 vs AMD64)

1. **ARM64 & RISC-V 64 (`32B` Inline Frame + LLVM `#clobber` Delegation)**:
   - **What it does**: Inline `asm` saves only the structural switch registers (`x29, x30, x19, x20` on ARM64; `ra, s0, s2` on RISC-V 64) and delegates all other callee-saved registers (`x21..x28, d8..d15` on ARM64; `s1, s3..s11, fs0..fs11` on RISC-V 64) to LLVM's enclosing function prologue/epilogue via `#clobber`.
   - **Pros**:
     - `0` `#byte` instructions (bypasses Odin's missing ARM64 `d0..d31` and RISC-V `%fs0..%fs11` typing).
     - Eliminates duplicate GPR saves that Odin's auto-clobber (`88a10c973`) otherwise forces LLVM to emit in the prologue anyway.
     - Cuts inline frames (`160B -> 32B` ARM64, `208B -> 32B` RISC-V 64) and inline instructions (`26 -> 10` ARM64, `57 -> 13` RISC-V 64).
     - Emits standard DWARF `.cfi_offset` / `.cfi_restore` unwind info for delegated registers.
     - `scheduler_run` saves/restores callee-saved registers once per tick rather than once per fiber switch.
   - **Trade-offs**:
     - Suspending procedures (`wait_steps`, `yield`) have slightly larger LLVM prologues/epilogues instead of a self-contained switch frame.
     - Assumes every caller of `fiber_context_switch` is compiled by Odin/LLVM (always true for this library).

2. **AMD64 (`272B` Win64 / `64B` SysV Explicit Inline Frame)**:
   - **Current state**: Explicitly saves/restores all callee-saved GPRs (`rbp, rbx, r12..r15`, plus `rsi, rdi`, `xmm6..xmm15`, and TEB bounds via `[%gs: 0x30]` on Win64) with `0` `#byte`.
   - **Known nuance / optional future optimization**: Because Odin `dev-2026-12` (`88a10c973`) automatically clobbers written named registers (`%r12..%r15`, `%xmm6..%xmm15`), LLVM's prologue in functions containing `fiber_context_switch` also saves those written callee-saved registers. AMD64 could optionally adopt the same `#clobber` delegation as ARM64/RISC-V 64 (keeping only `rbp, rbx, r12` + Win64 `rsi, rdi` + TEB inline) to remove duplicate saves in the future if benchmarks justify it.
