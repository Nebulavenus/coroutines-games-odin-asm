# Low-Level Hardware & Inline Assembly Architecture (`TECH_ASM.md`)

This technical document details the low-level hardware mechanics, inline assembly primitives, register preservation contracts, synthetic stack frame initialization, and compiler safety invariants across **AMD64 (x86-64)**, **ARM64 (AArch64)**, and **RISC-V 64 (RV64GC)** powering the **Odin Stackful Coroutine Engine**.

> [!NOTE]
> For WebAssembly (`js_wasm32`) Asyncify execution model, leaf yield protocols, and state machine unwinding, see [`TECH_WASM_ASYNCIFY.md`](./TECH_WASM_ASYNCIFY.md). For an in-depth breakdown of Odin's compiler internals, SSA liveness verification, and the future roadmap for high-level assembly context switching, see [`TECH_ODIN_INLINE_ASM_ANALYSIS.md`](./TECH_ODIN_INLINE_ASM_ANALYSIS.md).

---

## 1. Universal Multi-ISA Hardware Matrix

```
┌─────────────────────────────────────────────────────────────────────────────────────────┐
│                           UNIVERSAL MULTI-ISA HARDWARE MATRIX                           │
├───────────────────┬──────────────────────────┬──────────────────────────────────────────┤
│ Architecture      │ Target Devices           │ Frame Footprint & Preservation           │
├───────────────────┼──────────────────────────┼──────────────────────────────────────────┤
│ 1. AMD64 (x86-64) │ Intel / AMD Desktops,    │ Win64: 64B Inline + TEB + LLVM #clobber  │
│                   │ Servers, Steam Deck      │ SysV:  32B Inline + LLVM #clobber        │
│                   │                          │ Self-ID: %r12 (0 #byte)                  │
├───────────────────┼──────────────────────────┼──────────────────────────────────────────┤
│ 2. ARM64 (AArch64)│ Apple Silicon (M1–M4),   │ 32B Inline Frame + LLVM #clobber (0 #byte)│
│                   │ Linux ARM, Android, iOS, │ • Inline: FP (x29), LR (x30), x19, x20   │
│                   │ Switch, Win on ARM       │ • LLVM: x21–x28, d8–d15; Self-ID: %x19   │
├───────────────────┼──────────────────────────┼──────────────────────────────────────────┤
│ 3. RISC-V 64      │ Linux RISC-V, SBCs,      │ 32B Inline Frame + LLVM #clobber (0 #byte)│
│    (RV64GC)       │ VisionFive, Emulators    │ • Inline: ra, s0 (fp), s2 (+ 8B pad)     │
│                   │                          │ • LLVM: s1, s3–s11, fs0–fs11; ID: %s2    │
└───────────────────┴──────────────────────────┴──────────────────────────────────────────┘
```

---

## 2. Multi-ISA Context Switching Mechanics

The coroutine engine implements cooperative user-space context switching (green threads / fibers) directly in Odin using native inline assembly (`asm`).

A context switch consists of suspending the execution state of the currently executing fiber (or scheduler) and resuming a target fiber by swapping CPU register state and the hardware stack pointer.

```
                    ┌──────────────────────────────────────────────┐
                    │              CPU Context Switch              │
                    └──────────────────────┬───────────────────────┘
                                           │
         Active Fiber Stack                ▼                   Target Fiber Stack
    ┌─────────────────────────┐   mov [from], sp         ┌─────────────────────────┐
    │ ...                     │ ───────────────────────► │ ...                     │
    │ [Saved Non-Volatile GPR]│   mov sp, to             │ [Saved Non-Volatile GPR]│
    │ [Saved SIMD / Float]    │ ◄─────────────────────── │ [Saved SIMD / Float]    │
    │ Return Address / LR     │      ret (Resume)        │ Target Instruction Ptr  │
    └─────────────────────────┘                          └─────────────────────────┘
```

When switching between fibers:
1. The caller executes `fiber_context_switch(&from_rsp, to_rsp)`.
2. The non-volatile registers (GPRs and callee-saved SIMD/floating-point registers) are saved onto the current stack.
3. The active stack pointer is written to `from_rsp^`.
4. The target stack pointer is loaded from `to_rsp` into the CPU's stack pointer register.
5. Callee-saved SIMD/float and GPR registers are restored from the target stack in reverse order.
6. The CPU executes `ret` (or jumps to the Link Register), resuming execution on the target fiber.

---

## 3. ABI Register Preservation Specifications

### A. AMD64 (Windows x64 vs. System V AMD64)

| Register Class | Windows x64 ABI (Win64) | System V AMD64 ABI (Linux / macOS / BSD) | Engine Preservation Strategy |
| :--- | :--- | :--- | :--- |
| **Stack Pointer** | `%rsp` | `%rsp` | Swapped via memory operand |
| **Callee-Saved GPRs** | `%rbp`, `%rbx`, `%rsi`, `%rdi`, `%r12`, `%r13`, `%r14`, `%r15` | `%rbp`, `%rbx`, `%r12`, `%r13`, `%r14`, `%r15` | Pushed / popped sequentially on fiber stack |
| **Callee-Saved SIMD** | `%xmm6` through `%xmm15` (10 registers) | None (all XMM registers are volatile) | Stored / loaded via `movdqu` (160 bytes on stack) |
| **Caller-Saved GPRs** | `%rax`, `%rcx`, `%rdx`, `%r8`..`%r11` | `%rax`, `%rcx`, `%rdx`, `%rsi`, `%rdi`, `%r8`..`%r11` | Declared in `#clobber` |
| **Self-Identity Register** | `%r12` | `%r12` | Bound to `^Fiber` across fiber lifecycle |

---

### B. ARM64 (AAPCS64 Standard ABI — 0 `#byte`)

| Register Class | Registers Preserved | Size | Engine Preservation Strategy |
| :--- | :--- | :--- | :--- |
| **Stack Pointer** | `%sp` (16-byte aligned) | 8B | Hardware enforced 16-byte aligned accesses |
| **Frame / Link Regs** | `%x29` (FP) + `%x30` (LR / Return Address) | 16B | Stored / loaded via `stp`/`ldp %x29, %x30, #pre/#post [%sp -/+ 32]` |
| **Self-ID + Pair** | `%x19` (Self-ID) + `%x20` | 16B | Stored / loaded via `stp`/`ldp %x19, %x20, [%sp + 16]` |
| **Other Callee-Saved GPR/SIMD** | `%x21`–`%x28`, `%d8`–`%d15` | LLVM frame | Delegated to LLVM prologue/epilogue via `#clobber %x21..%x28`, `#clobber %v0..%v31` (+ `#clobber %x18` on non-Darwin/Windows, `#clobber %flags`) |
| **Inline Frame Size** | **32 Bytes** | 32B | Strictly 16-byte aligned; 10 instructions inline (`0` `#byte`) |
| **Self-Identity Register** | `%x19` | 8B | Extracted via high-level inline `get_x19_reg()` |

---

### C. RISC-V 64 (RV64GC / LP64D ABI — 0 `#byte`)

| Register Class | Registers Preserved | Size | Engine Preservation Strategy |
| :--- | :--- | :--- | :--- |
| **Stack Pointer** | `%sp` (`x2`, 16-byte aligned) | 8B | 16-byte aligned frame offset |
| **Return / Frame / Self-ID** | `%ra` (`x1`), `%s0` (`x8`/fp), `%s2` (`x18`) | 24B | Stored / loaded via `sd`/`ld` at `[%sp + 0/8/16]` |
| **Other Callee-Saved GPR/FPR** | `%s1`, `%s3`–`%s11`, `%fs0`–`%fs11` | LLVM frame | Delegated to LLVM prologue/epilogue via `#clobber` |
| **Alignment Pad** | 1 slot (8 bytes) | 8B | Padded to 32B for strict 16-byte alignment |
| **Inline Frame Size** | **32 Bytes** | 32B | `addi %sp, %sp, -32` / `addi %sp, %sp, 32`; 13 instructions inline (`0` `#byte`) |
| **Self-Identity Register** | `%s2` (`x18`) | 8B | Extracted via high-level inline `get_s2_reg()` |

---

### D. Symbolic Resume Label Capture Across Architectures
Because Odin inlines `asm(...)` templates directly into calling procedures (`wait_steps`, `scheduler_step`), no `call`/`bl`/`jal` instruction is emitted at the call site. To resume cleanly at the end of the template when switched back in, all three architectures capture the address of the trailing `.switch_done:` label using high-level symbolic instructions:
* **AMD64 (`asm_amd64.odin`)**: `lea %rax, [.switch_done]; push %rax` pushes the RIP-relative resume address onto the stack, and Windows x64 loads the TEB self-pointer natively via `mov %rax, [%gs: 0x30]` (`0` `#byte` directives across the entire file).
* **ARM64 (`asm_arm64.odin`)**: `adr %x30, .switch_done` loads the PC-relative address of `.switch_done:` into `%x30` (LR) before `stp %x29, %x30, #pre [%sp - 160]`, and `ldp %x29, %x30, #post [%sp + 160]` + `ret` jumps directly to `.switch_done:` on the restored fiber's stack.
* **RISC-V 64 (`asm_riscv64.odin`)**: `lla %ra, .switch_done` expands to `auipc + addi` to load `.switch_done:` into `%ra` before `sd %ra, [%sp + 0]`, so `jalr %zero, %ra, 0` jumps directly to `.switch_done:` on the restored fiber's stack.

### E. High-Level Inline Assembly Register & Stack Extractors
For register and stack-pointer inspection, the engine uses **100% pure high-level Odin inline assembly templates** (zero `#byte` directives across all architectures). Since Odin `dev-2026-12`, `%rsp`/`%sp` is implicitly defined on entry and live on exit, so `#preserve %rsp`/`#preserve %sp` is not needed:
* **Fiber Self-Identity Registers**:
  ```odin
  // AMD64
  get_r12_reg :: asm() -> (res: rawptr) [ res = %r12 ] { mov res, %r12 }
  // ARM64
  get_x19_reg :: asm() -> (res: rawptr) [ res = %x19 ] { mov res, %x19 }
  // RISC-V 64
  get_s2_reg  :: asm() -> (res: rawptr) [ res = %s2 ]  { addi res, %s2, 0 }
  ```
* **Active Stack Pointer Extraction**:
  ```odin
  // AMD64
  get_rsp :: asm() -> (sp: rawptr) [ sp = %rax, #volatile ] { mov sp, %rsp }
  // ARM64
  get_sp  :: asm() -> (sp: rawptr) [ sp = %x0, #volatile ]  { mov sp, %sp }
  // RISC-V 64
  get_sp  :: asm() -> (sp: rawptr) [ sp = %a0, #volatile ]  { addi sp, %sp, 0 }
  ```

### F. Compiler Safety & SSA Invariants
Modern optimizing compilers (LLVM in Odin) perform aggressive DCE, CSE, red-zone allocation, and register caching across procedure calls. Every `fiber_context_switch` template enforces four invariants:
1. **`#align_stack` Directive**: Required by Odin `dev-2026-12` (`#8464`) for any template that pushes, calls, or writes `%rsp`/`%sp`; enforces stack alignment and disables SysV red-zone storage below `%rsp`.
2. **`#volatile` Directive**: Prevents the backend from eliminating, duplicating, or reordering the switch.
3. **Caller-Saved Register Clobbers**: Volatile registers are listed with `#clobber %reg` and `#clobber %flags` (while written named registers are automatically clobbered by Odin `dev-2026-12`).
4. **Memory Barrier (`#clobber memory`)**: Forces LLVM to flush and reload memory state across fiber suspension points.

---

## 4. Synthetic Stack Frame Initialization

When a fiber is acquired from the pool, `fiber_synthesize_initial_stack` sets up a bootstrap stack frame so that the first context switch enters `fiber_trampoline_entry` cleanly:

### AMD64 Windows Frame (64B)
* `top - 8`: Dummy alignment pad (`RSP % 16 == 8` on entry).
* `top - 16`: `rawptr(fiber_trampoline_entry)` (RET).
* `top - 24`: `nil` (`%rbp`).
* `top - 32`: `rawptr(fiber)` (`%r12`).
* `top - 64..32`: Windows TEB `StackBase`, `StackLimit`, `DeallocationStack` (+ 8B pad).

### AMD64 System V Frame (32B)
* `top - 8`: Dummy alignment pad (`RSP % 16 == 8` on entry).
* `top - 16`: `rawptr(fiber_trampoline_entry)` (RET).
* `top - 24`: `nil` (`%rbp`).
* `top - 32`: `rawptr(fiber)` (`%r12`).

### ARM64 Frame (32B)
* `sp + 0`: `x29 = nil`, `x30 = rawptr(fiber_trampoline_entry)` (LR).
* `sp + 16`: `x19 = rawptr(fiber)`, `x20 = nil`.

### RISC-V 64 Frame (32B)
* `sp + 0`: `ra = rawptr(fiber_trampoline_entry)`.
* `sp + 8`: `s0 = nil` (FP).
* `sp + 16`: `s2 = rawptr(fiber)`.
* `sp + 24`: 8-byte alignment pad.

---

## 5. Verification & Cross-Architecture CI Matrix

The engine is verified across all targets via automated test runners:
```powershell
# Native Windows Host (All 197 unit tests: 146 core + 51 sync)
.\build.ps1 test

# Cross-Target Static Compilation Validation (All 7 targets)
.\build.ps1 check-all

# WSL2 QEMU Core Unit Test Suite (All 146 core tests on ARM64 & RISC-V 64)
.\build.ps1 test-arm64
.\build.ps1 test-riscv64

# WSL2 QEMU 10,000 Concurrent Fiber Benchmarks
.\run_wsl_qemu.ps1 bench
```
* **GitHub Actions CI Matrix**: Tests native AMD64 (Windows/Ubuntu), native Apple Silicon ARM64 (`macos-14`), and QEMU-emulated Linux ARM64 and RISC-V 64 on every commit.
