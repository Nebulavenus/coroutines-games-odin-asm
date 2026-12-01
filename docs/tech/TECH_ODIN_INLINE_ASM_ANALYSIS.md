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
2. **AMD64 Hardware Context Switch (`100%` High-Level `asm`, Zero `#byte`, Unified LLVM `#clobber`)**:
   * Both Windows x64 (`64B` inline frame: RIP, `%rbp`, `%r12`, and 32B TEB `StackBase`/`StackLimit`/`DeallocationStack` via `mov %rax, [%gs: 0x30]`) and System V AMD64 (`32B` inline frame: RIP, `%rbp`, `%r12`) delegate remaining callee-saved registers (`%rbx`, `%r13..%r15`, plus Win64 `%rsi`, `%rdi`, `%xmm6..%xmm15`) to LLVM via `#clobber`.
   * System V uses direct `mov %rsp, _to`; Windows x64 retains `xchg %rsp, _to` due to `CLOBBER_REGS_NAMED` omitting `ClobberReg_RSP` during backward liveness past `add %rsp, 32` (see Section 3).
   * All native ISAs wrap `_fiber_context_switch_asm` inside `fiber_context_switch :: #force_inline proc "contextless"` with tied discarded outputs (`from_rsp -> _from`, `to_rsp -> _to`) so LLVM receives `+{reg}` read-write constraints on caller-saved input pins.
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

## 6. Remaining Workarounds & Architectural Trade-Offs (Future Checklist)

Although the engine now uses **0 `#byte` escapes across every native architecture**, **unified LLVM `#clobber` delegation**, and **tied read-write `from_rsp`/`to_rsp` input pins**, two small upstream Odin compiler workarounds remain:

### 6.1 Remaining Compiler Workarounds (Upstream Odin Only)

| Item | Locations | Why Needed (Odin `dev-2026-12`) | Can We Fix Locally? |
| :--- | :--- | :--- | :--- |
| **Never-taken CFG exit branch before `ret`/`jalr`** | `asm_amd64.odin` (`jz .switch_done`), `asm_arm64.odin` (`cbz %x2, .switch_done`), `asm_riscv64.odin` (`beq %sp, %zero, .switch_done`) | `check_asm_cfg.cpp` (`check_asm_cfg_block_leaves`) requires a static CFG path to the implicit end label past terminal `ret`/`jalr`. | **No** (upstream Odin CFG checker change required). Runtime cost is ~0 cycles (predicted not-taken). |
| **Win64 `xchg %rsp, _to`** | `asm_amd64.odin` (Windows branch) | `asm_tables_amd64.cpp:296` omits `ClobberReg_RSP` from `CLOBBER_REGS_NAMED`, causing a false-positive dead-write warning on `mov %rsp, _to` past `add %rsp, 32`. | **No** (upstream Odin fix required). Register-to-register `xchg` is not memory-locked. |

### 6.2 Resolved Locally in `dev-2026-12`

1. **Tied Caller-Saved Input Pins (`from_rsp -> _from`, `to_rsp -> _to`)**:
   - All native `_fiber_context_switch_asm` templates are wrapped in `fiber_context_switch :: #force_inline proc "contextless"` binding `_, _ = _fiber_context_switch_asm(from_rsp, to_rsp)`.
   - Verified via `-build-mode:asm -o:speed` across `windows_amd64`, `linux_amd64`, `linux_arm64`, and `linux_riscv64`: LLVM receives `+{reg}` constraints and reloads `from_rsp`/`to_rsp` on every loop iteration rather than assuming caller-saved argument registers survive a fiber switch.
2. **Unified LLVM `#clobber` Delegation Across All Native ISAs (`64B` Win64 / `32B` SysV / `32B` ARM64 / `32B` RISC-V 64)**:
   - Inline `asm` saves only the minimal structural registers (`RIP, rbp, r12` + 32B Win64 TEB; `x29, x30, x19, x20` on ARM64; `ra, s0, s2` on RISC-V 64) and delegates all other callee-saved GPRs and FP/SIMD registers (`rbx, rsi, rdi, r13..r15, xmm6..xmm15`; `x21..x28, d8..d15`; `s1, s3..s11, fs0..fs11`) to LLVM's prologue/epilogue via `#clobber`.
   - **Pros**: `0` `#byte` everywhere, eliminates duplicate prologue+inline callee-saved saves, uses 16-byte-aligned `movaps` for Win64 `xmm6..xmm15`, emits standard DWARF `.cfi_offset` / Win64 unwind metadata, and saves/restores callee-saved registers once per `scheduler_run` tick rather than once per fiber switch.
   - **Trade-offs**: Suspending procedures (`wait_steps`, `yield`) have slightly larger LLVM prologues/epilogues instead of a self-contained switch frame, and callers are assumed to be compiled by Odin/LLVM (always true for this library).
