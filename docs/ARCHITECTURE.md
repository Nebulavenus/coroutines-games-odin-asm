# Architecture Specification: Stackful Structured Concurrency in Odin

This document describes the architecture of the **Verse / SkookumScript-inspired Stackful Coroutine Engine** implemented in Odin using native **inline assembly (`asm`)** on AMD64, ARM64, and RISC-V 64, and **Binaryen Asyncify with per-fiber linear-memory shadow stacks** on WebAssembly (`js_wasm32`).

---

# 1. Design Philosophy: Native Stackful Structured Concurrency

Traditional gameplay scripting often falls back to manual state-machine switches, callback chains, or heap-allocated stackless AST nodes where native `for`/`if`/local-variable control flow is lost.

With Odin's inline `asm` templates (and per-fiber shadow stacks on WebAssembly), coroutines are **lightweight cooperative green threads (Fibers)**:
- Coroutines are **regular Odin procedures** with standard local variables, loops, pointers to stack locals, and control flow.
- Pausing execution (`wait`, `yield`, `race`, `sync`) is a direct register context switch taking **~15–20 nanoseconds** on native CPUs.
- **Verse / SkookumScript structured concurrency** (`sync`, `race`, `rush`, `fallback`, `branch_scoped`, `Fiber_Scope`, and hierarchical bottom-up cancellation) is built directly into an intrusive parent-child fiber tree with zero gameplay heap allocations.

---

# 2. Deconstructing the SkookumScript Concurrency Model

SkookumScript’s gameplay scripting model relies on five core pillars:

```
                      [ Parent Coroutine ]
                               │
            ┌──────────────────┴──────────────────┐
            ▼                                     ▼
      sync { A, B }                         race { C, D }
      (Waits for both)                   (First wins, aborts other)
     ┌──────┴──────┐                           ┌──────┴──────┐
     ▼             ▼                           ▼             ▼
  [Task A]      [Task B]                    [Task C]      [Task D]
```

1. **Sequential Linearity:** Code reads top-to-bottom. Yielding does not lose call-stack context.
2. **`sync` (Parallel Join):** Spawns $N$ concurrent branches and suspends the parent. The parent resumes *only when all branches finish successfully*. If any branch fails, all sibling branches are cancelled immediately.
3. **`race` (First-to-Succeed Preemption):** Spawns $N$ concurrent branches. The moment *any* branch completes successfully (`.Completed`), all other competing branches are **instantly aborted and cleaned up**. Sibling branches that call `fail(f)` drop out without winning. If all branches fail, `race` returns `-1`.
4. **`rush` (First-to-Succeed Partial Join):** Spawns $N$ concurrent branches. Resumes parent as soon as the first branch completes successfully, but **losing branches are NOT cancelled**; their join coordinators are detached and they continue executing concurrently in the background as scoped children of the parent.
5. **`branch_scoped` (Parent-Bound Fire-and-Forget):** Spawns a background task attached to the parent's lifetime without suspending the parent. If the parent completes or is cancelled, all scoped branches are cleanly aborted bottom-up.
6. **Hierarchical Lifetime & Scope Guarding:** Coroutines are attached to an owner (e.g., an `Enemy` or a parent task). If the owner dies or the parent aborts, the entire sub-tree of child fibers is guaranteed to be terminated.
7. **No Manual Ref-Counting (`Rc` Elimination):** Because each coroutine has its own stack frame, local variables remain safely on the stack across yields.

---

# 3. Technical Core: How Inline ASM Enables This

### A. The Multi-ISA Context Switch (`asm` primitive)
To switch between the **Scheduler Stack** and a **Coroutine Fiber Stack**, we only need to preserve the **non-volatile (callee-saved) registers** as dictated by the target ABI standard:

* **AMD64 / x86-64 (Windows x64 & System V ABI) — 100% High-Level `asm` (Zero `#byte`):**
  - Inline switch frame: saved RIP, `%rbp`, `%r12` (self-ID), plus 32B Windows TEB bounds via `mov %rax, [%gs: 0x30]` (`64B` Win64 / `32B` SysV); `%rbx`, `%r13..%r15` (and Win64 `%rsi`, `%rdi`, `%xmm6..%xmm15`) preserved natively by LLVM prologue/epilogue via `#clobber`, with tied `from_rsp -> _from` / `to_rsp -> _to` input-output pins wrapped in `#force_inline proc "contextless"`.
  - Self-Identity Register: `%r12`.
  - Resume RIP Capture: `lea %rax, [.switch_done]; push %rax` / `jz .switch_done; ret; .switch_done:`.
* **ARM64 / AArch64 (AAPCS64 Standard) — 100% High-Level `asm` (Zero `#byte`):**
  - Inline switch frame: `x29` (FP), `x30` (LR), `x19` (self-ID), `x20` via `#pre`/`#post` SP writeback (`32B`, 16-byte aligned); `x21`–`x28` and `d8`–`d15` preserved natively by LLVM prologue/epilogue via `#clobber %x21..%x28`, `#clobber %v0..%v31` (+ `#clobber %x18` on non-Darwin/Windows, `#clobber %flags`).
  - Self-Identity Register: `%x19`.
  - Resume Address Capture: `adr %x30, .switch_done` / `cbz %x2, .switch_done; ret; .switch_done:`.
  - Stack frame: Strictly 16-byte aligned, 32 bytes (`#align_stack`, `#volatile`).
* **RISC-V 64 (LP64D Standard) — 100% High-Level `asm` (Zero `#byte`):**
  - Inline switch frame: `ra` (x1), `s0` (x8 / fp), `s2` (x18, self-ID) (`32B`, 16-byte aligned); `s1`, `s3`–`s11`, and `fs0`–`fs11` preserved natively by LLVM prologue/epilogue via `#clobber`.
  - Self-Identity Register: `%s2` (`x18`).
  - Resume Address Capture: `lla %ra, .switch_done` / `beq %sp, %zero, .switch_done; jalr %zero, %ra, 0; .switch_done:`.
  - Stack frame: Strictly 16-byte aligned, 32 bytes (`#align_stack`, `#volatile`).

### B. Inlined Template Expansion & Symbolic Resume Label Capture
In Odin, `asm(...)` templates are inlined directly into callers (`wait_steps`, `scheduler_step`). Because no `call`/`bl`/`jal` instruction is emitted at the call site, the context switcher explicitly captures the address of the trailing `.switch_done:` label (`lea %rax, [.switch_done]` on AMD64, `adr %x30, .switch_done` on ARM64, `lla %ra, .switch_done` on RISC-V 64) before saving registers.

### C. Caller-Saved Register Clobber Directives
Because context switching transfers execution between fibers, all caller-saved registers (`%x2`..`%x17`, `%v0`..`%v7`, `%v16`..`%v31` on ARM64; `%t0`..`%t6`, `%a2`..`%a7` on RISC-V 64) are explicitly declared with individual `#clobber` specifications, forcing the Odin register allocator to safely spill local variables to memory across yields.

### D. Preserving Odin's `runtime.Context`
Odin passes an implicit `context` structure to procedures. When switching stacks, the library saves and restores the fiber's `context` (which includes custom allocators, temporary allocators, logger, and user data) so that Odin's runtime invariants are never broken.

### E. Stack Memory Strategy (Zero OS Thread Overhead)
- **Preallocated Stack Pools:** Instead of allocating memory dynamically for every coroutine, the scheduler maintains an array/pool of fixed-size stack arenas (e.g., **16 KB to 64 KB** each).
- **Recycling:** When a fiber finishes or is aborted, its stack is returned to the free list immediately.
- **Cache Locality:** 1,000 active fibers at 32 KB each consume ~32 MB of virtual memory—completely negligible on modern hardware.

### F. High-Level Inline Assembly Register & Stack Extractors
For operations with well-defined dataflow, the engine uses pure high-level Odin inline assembly templates (in Odin `dev-2026-12`, `%rsp`/`%sp` is implicitly defined on entry):
* **Fiber Self-Identity Registers**: `get_r12_reg` (`mov res, %r12` on AMD64), `get_x19_reg` (`mov res, %x19` on ARM64), `get_s2_reg` (`addi res, %s2, 0` on RISC-V 64).
* **Active Stack Pointer Extraction**: `get_rsp` (`mov sp, %rsp` on AMD64) and `get_sp` (`mov sp, %sp` on ARM64, `addi sp, %sp, 0` on RISC-V 64) — 100% `#byte`-free across all architectures.

---

# 4. Deep-Dive Design: Solving the Hardest Problems

### Problem 1: How does `race` abort siblings without corrupting memory?
In a stackless system, cancelling a node is trivial (you just stop ticking it). In a **stackful** system, abruptly dropping a fiber while it is in the middle of execution could leak heap memory or leave locks open if not handled properly.

**Proposed Solution: Collaborative Unwinding + Poisoning**
1. **Cancellation Flag:** Every fiber has a `cancellation_requested` status.
2. **Cancellation Points:** Whenever a fiber calls `yield()`, `wait(t)`, `sync()`, or `race()`, the scheduler checks this flag. If cancelled, the scheduler throws a cancellation signal / returns an exit code that unwinds the procedure cleanly via native Odin `defer` statements.
3. **Hard Abort Fallback:** If a parent is forcibly destroyed (e.g., enemy entity dead), child fibers can be immediately recycled back to the pool, while executing any registered explicit destructors.

### Problem 2: How to handle `sync` and `race` ergonomically in Odin?
Instead of creating complex tree-building functions like `seq(sync(loop(...)))`, we can pass standard Odin procedures or closures to `sync` and `race` blocks:

```odin
// Conceptual API Example
boss_behavior :: proc(fiber: ^Fiber, boss: ^Boss) {
    // Phase 1: Race between health threshold and attacks
    fiber_race(fiber, 
        proc(f: ^Fiber, b: ^Boss) {
            for b.hp >= 400 {
                yield(f)
            }
        },
        proc(f: ^Fiber, b: ^Boss) {
            fiber_sync(f,
                proc(f: ^Fiber, b: ^Boss) { boss_patrol(f, b) },
                proc(f: ^Fiber, b: ^Boss) { boss_shoot_loop(f, b) },
            )
        },
        boss,
    )

    // Phase 2: Runs only after Phase 1 finishes (either HP dropped or attack completed)
    boss_enrage_sequence(fiber, boss)
}
```

### Problem 3: Eliminating the `Rc` System Entirely
In your current codebase, you wrote:
```odin
Payload :: struct { game: ^Game_World, id: int }
p := rc_new(Payload{game, id})
defer rc_dec(p)
// manual callback thunking...
```
With stackful coroutines, this entire concept is deleted. You simply write:
```odin
wizard_attack :: proc(f: ^Fiber, game: ^Game_World, enemy_id: int) {
    // Local variables live on this fiber's stack frame!
    enemy := find_enemy(game, enemy_id)
    if enemy == nil do return

    enemy.telegraph_timer = 0.8
    wait_seconds(f, 0.8)

    // Re-verify after wait
    enemy = find_enemy(game, enemy_id)
    if enemy == nil do return

    spawn_fireball(game, enemy.pos)
}
```

---

# 5. Proposed Architecture Overview

```
┌──────────────────────────────────────────────────────────────┐
│                       COROUTINE ENGINE                       │
├──────────────────────────────────────────────────────────────┤
│ 1. Scheduler / Dispatcher                                    │
│    - Ticks root fibers on the main game thread.              │
│    - Manages Time (Game Time vs. Real Time).                 │
│    - Handles Sleeping Queues (Timer min-heaps).              │
│                                                              │
│ 2. Fiber Pool & Stack Manager                                │
│    - Pre-allocated stack memory blocks (16KB–64KB).          │
│    - Free-list recycler.                                     │
│                                                              │
│ 3. Assembly Context Switcher (asm Templates)                 │
│    - asm_context_switch(from_rsp, to_rsp)                    │
│    - asm_fiber_entry_trampoline()                            │
│                                                              │
│ 4. Structured Concurrency Tree                               │
│    - Parent-Child links.                                     │
│    - race() / sync() / branch() coordinators.                │
│    - Scoped Cancellation & Unwind propagation.               │
│                                                              │
│ 5. Diagnostics & Visual Debugger                             │
│    - Tree inspection (Fiber hierarchy, stack usage, status). │
│    - Real-time pause/step/resume.                            │
└──────────────────────────────────────────────────────────────┘
```

---

# 6. Evaluation: What We Gain vs. What We Must Watch Out For

### Major Gains:
1. **10x Developer Productivity:** You write normal Odin code with `for`, `if`, local pointers, and natural indentation instead of building tagged-union syntax trees.
2. **Zero `Rc` Boilerplate:** Local variables live on the fiber stack across yields.
3. **True Structured Concurrency:** `race` and `sync` behave like native control flow constructs.
4. **Performance:** Context switching between fibers in pure ASM takes ~10–20 instructions (sub-20 nanoseconds), easily allowing thousands of concurrent game tasks per frame.

### Key Considerations:
1. **Stack Size & Overflow:** Stacks will be fixed size (e.g., 32KB). Game scripting should avoid allocating large arrays directly on the stack (heap/allocator should be used for big buffers). Guard pages can be added in debug mode to catch overflows.
2. **Platform ABI differences:** The inline `asm` template must handle Windows x64 register calling conventions (`xmm6-xmm15`, shadow stack space) vs. System V (Linux/macOS).
3. **Temp Allocator Management:** Each fiber should either have its own scoped temporary allocator or reset `context.temp_allocator` cleanly on yields.

---

# Next Step

Once you review this analysis, let me know if you would like to proceed to:
1. **The Low-Level ASM Context Switch Specification:** Define the exact register state, trampoline, and stack layout for Windows/Linux x64.
2. **The Scheduler & Fiber Tree Design:** Define the data structures for managing `race`, `sync`, timeouts, and hierarchical cancellation.
3. **The High-Level API Design:** Draft the exact Odin syntax and ergonomics for gameplay programmers.

# Low-Level ASM Context Switch Specification
**Target Architectures:** `windows_amd64` (Microsoft x64 ABI) & `linux_amd64` / `darwin_amd64` (System V AMD64 ABI)  
**Implementation Mechanism:** Odin inline `asm` templates + stack-frame synthesis

---

## 1. Register Preservation Matrix

A cooperative context switch does not preempt arbitrary instructions; it is a **voluntary yield**. Therefore, we only need to preserve the **callee-saved (non-volatile) registers** defined by each ABI. All caller-saved registers are assumed clobbered across yields by the compiler.

| Register Class | Windows x64 (Microsoft ABI) | Linux / macOS (System V ABI) |
| :--- | :--- | :--- |
| **GPRs (Callee-Saved)** | `rbx`, `rbp`, `rdi`, `rsi`, `r12`, `r13`, `r14`, `r15` | `rbx`, `rbp`, `r12`, `r13`, `r14`, `r15` |
| **GPRs (Volatile)** | `rax`, `rcx`, `rdx`, `r8`, `r9`, `r10`, `r11` | `rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8`, `r9`, `r10`, `r11` |
| **SIMD (Callee-Saved)** | `xmm6` through `xmm15` (lower 128-bits) | **None** (all `xmm0`–`xmm15` are volatile) |
| **Stack Pointer** | `rsp` (16-byte aligned before `call`) | `rsp` (16-byte aligned before `call`) |
| **Shadow Space** | **32 bytes** allocated by caller | **None** (128-byte Red Zone below `rsp` ignored) |

> **Note on Windows `rdi` / `rsi`:** In System V, `rdi` and `rsi` are argument registers (volatile). In Windows x64, `rdi` and `rsi` are **non-volatile** and must be saved.

---

## 2. Stack Memory Layout & Alignment

### A. Alignment Invariants
1. AMD64 requires `%rsp` to be **16-byte aligned** immediately before any `call` instruction.
2. When a procedure is entered (immediately after `call`), `%rsp % 16 == 8` (because the 8-byte return address was pushed).
3. The context switch frame must preserve 16-byte alignment so that SIMD vector operations (`movaps`, SSE/AVX) inside fibers or scheduler routines do not cause hardware alignment faults (`#GP`).

### B. Stack Frame Layouts During Context Switch

```
System V AMD64 Stack Frame                 Windows x64 Stack Frame
┌───────────────────────────────┐ High    ┌───────────────────────────────┐ High
│       ... Older Frames ...    │         │       ... Older Frames ...    │
├───────────────────────────────┤         ├───────────────────────────────┤
│ Return Address (Instruction)  │ +0x38   │ Return Address (Instruction)  │ +0xE8
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved RBP                     │ +0x30   │ Saved RBP                     │ +0xE0
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved RBX                     │ +0x28   │ Saved RBX                     │ +0xD8
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved R12                     │ +0x20   │ Saved RSI                     │ +0xD0
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved R13                     │ +0x18   │ Saved RDI                     │ +0xC8
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved R14                     │ +0x10   │ Saved R12                     │ +0xC0
├───────────────────────────────┤         ├───────────────────────────────┤
│ Saved R15                     │ +0x08   │ Saved R13                     │ +0xB8
├───────────────────────────────┤ ◄── RSP ├───────────────────────────────┤
│ (Active Stack Growth Area)    │ Low     │ Saved R14                     │ +0xB0
└───────────────────────────────┘         ├───────────────────────────────┤
                                          │ Saved R15                     │ +0xA8
                                          ├───────────────────────────────┤
                                          │ Saved XMM6  (16 bytes)        │ +0x98
                                          │ Saved XMM7  (16 bytes)        │ +0x88
                                          │ Saved XMM8  (16 bytes)        │ +0x78
                                          │ Saved XMM9  (16 bytes)        │ +0x68
                                          │ Saved XMM10 (16 bytes)        │ +0x58
                                          │ Saved XMM11 (16 bytes)        │ +0x48
                                          │ Saved XMM12 (16 bytes)        │ +0x38
                                          │ Saved XMM13 (16 bytes)        │ +0x28
                                          │ Saved XMM14 (16 bytes)        │ +0x18
                                          │ Saved XMM15 (16 bytes)        │ +0x08
                                          ├───────────────────────────────┤ ◄── RSP
                                          │ (Active Stack Growth Area)    │ Low
                                          └───────────────────────────────┘
```

---

## 3. The Context Switch (`asm` Templates)

The switch function `fiber_context_switch(from_rsp: ^^rawptr, to_rsp: ^rawptr)` performs an atomic swap:
1. Pushes the current fiber's non-volatile state onto its stack.
2. Stores the resulting `%rsp` into `from_rsp^`.
3. Loads `%rsp` from `to_rsp`.
4. Pops the new fiber's non-volatile state from its stack.
5. Executes `ret` (which pops the return address into `%rip`, resuming the target fiber).

### A. System V (Linux / macOS amd64) Specification

```odin
// System V: Preserves 6 GPRs (48 bytes) + Return Address (8 bytes) = 56 bytes.
// With caller's push RIP, total delta is 64 bytes (maintains 16-byte alignment).
asm_context_switch_sysv :: asm(from_rsp: ^^rawptr, to_rsp: ^rawptr) [
    from_rsp = %rdi,
    to_rsp   = %rsi,
    #clobber flags,
    #clobber memory,
] {
    // 1. Save Callee-Saved Registers
    push %rbp
    push %rbx
    push %r12
    push %r13
    push %r14
    push %r15

    // 2. Swap Stack Pointers
    mov [%rdi], %rsp
    mov %rsp, %rsi

    // 3. Restore Callee-Saved Registers for target fiber
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rbx
    pop %rbp

    // 4. Jump to target fiber's saved RIP
    ret
}
```

### B. Windows x64 (Microsoft ABI) Specification

```odin
// Windows x64: Preserves 8 GPRs (64 bytes) + 10 XMM regs (160 bytes) + Return Address (8 bytes) = 232 bytes.
// To guarantee 16-byte alignment before SIMD saves, stack adjustments are aligned.
asm_context_switch_windows :: asm(from_rsp: ^^rawptr, to_rsp: ^rawptr) [
    from_rsp = %rcx,
    to_rsp   = %rdx,
    #clobber flags,
    #clobber memory,
] {
    // 1. Save Callee-Saved GPRs
    push %rbp
    push %rbx
    push %rsi
    push %rdi
    push %r12
    push %r13
    push %r14
    push %r15

    // 2. Save Callee-Saved XMM Registers (160 bytes)
    sub %rsp, 160
    movdqu [%rsp + 0x00], %xmm15
    movdqu [%rsp + 0x10], %xmm14
    movdqu [%rsp + 0x20], %xmm13
    movdqu [%rsp + 0x30], %xmm12
    movdqu [%rsp + 0x40], %xmm11
    movdqu [%rsp + 0x50], %xmm10
    movdqu [%rsp + 0x60], %xmm9
    movdqu [%rsp + 0x70], %xmm8
    movdqu [%rsp + 0x80], %xmm7
    movdqu [%rsp + 0x90], %xmm6

    // 3. Swap Stack Pointers
    mov [%rcx], %rsp
    mov %rsp, %rdx

    // 4. Restore Callee-Saved XMM Registers
    movdqu %xmm6,  [%rsp + 0x90]
    movdqu %xmm7,  [%rsp + 0x80]
    movdqu %xmm8,  [%rsp + 0x70]
    movdqu %xmm9,  [%rsp + 0x60]
    movdqu %xmm10, [%rsp + 0x50]
    movdqu %xmm11, [%rsp + 0x40]
    movdqu %xmm12, [%rsp + 0x30]
    movdqu %xmm13, [%rsp + 0x20]
    movdqu %xmm14, [%rsp + 0x10]
    movdqu %xmm15, [%rsp + 0x00]
    add %rsp, 160

    // 5. Restore Callee-Saved GPRs
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rdi
    pop %rsi
    pop %rbx
    pop %rbp

    // 6. Jump to target fiber's saved RIP
    ret
}
```

---

## 4. The Trampoline & Initial Stack Synthesis

When a fiber is initialized, it has not run yet. We synthesize its stack to look **identical** to a fiber suspended in `fiber_context_switch`. When the scheduler first switches to it, the `ret` instruction jumps cleanly into a bootstrap trampoline.

### The Universal Register Passing Trick
To avoid ABI-specific argument shuffling during startup:
1. We initialize the synthetic saved `%r12` slot with the `^Fiber` pointer.
2. In both ABIs, `%r12` is non-volatile.
3. When `fiber_context_switch` pops `%r12` and executes `ret`, the CPU jumps to `fiber_trampoline_entry` with `%r12` guaranteed to point to the fiber instance!

```
                  INITIAL SYNTHETIC STACK (Windows x64 Example)
Top of Stack (stack_base + stack_size)
    │
    ├── [0x00] Alignment padding (to ensure 16-byte boundary)
    ├── [-0x08] Return Address = rawptr(fiber_trampoline_entry)
    ├── [-0x10] Saved RBP      = nil
    ├── [-0x18] Saved RBX      = nil
    ├── [-0x20] Saved RSI      = nil
    ├── [-0x28] Saved RDI      = nil
    ├── [-0x30] Saved R12      = rawptr(fiber_ptr)  <-- Holds ^Fiber instance
    ├── [-0x38] Saved R13      = nil
    ├── [-0x40] Saved R14      = nil
    ├── [-0x48] Saved R15      = nil
    ├── [-0xE8] Saved XMM6..15 = [160 bytes of zeros]
    │
    └── Initial SP (stored in fiber.saved_sp)
```

### The Trampoline Procedure

```odin
// Universal Entry Trampoline
// When entered: %r12 contains ^Fiber
fiber_trampoline_entry :: proc "c" () {
    // 1. Recover Fiber pointer from %r12
    fiber: ^Fiber
    when ODIN_ARCH == .amd64 {
        #no_bounds_check {
            // Retrieve %r12 into fiber variable
            fiber = get_r12_reg()
        }
    }

    // 2. Establish Odin context
    // This restores custom allocators, loggers, and user pointers
    context = fiber.stored_context

    // 3. Execute User Procedure
    if fiber.entry_proc != nil {
        fiber.entry_proc(fiber, fiber.user_data)
    }

    // 4. Mark Fiber as completed
    fiber.status = .Completed

    // 5. Yield back to Scheduler forever (Fiber is now dead, to be recycled)
    fiber_yield_final(fiber)
}

get_r12_reg :: asm() -> (res: ^Fiber) [ res = %r12 ] {
    // No-op: r12 already contains the value, binding assigns it to res
}
```

---

## 5. Odin Runtime Context & Safety Invariants

### A. Context Preservation
Every fiber struct stores a private `runtime.Context`:
```odin
Fiber :: struct {
    saved_sp:       rawptr,
    stack_base:     rawptr,
    stack_size:     uint,
    status:         Fiber_Status,
    stored_context: runtime.Context,
    
    // Concurrency Hierarchy
    parent:         ^Fiber,
    first_child:    ^Fiber,
    next_sibling:   ^Fiber,
    
    // User Entry
    entry_proc:     proc(f: ^Fiber, user_data: rawptr),
    user_data:      rawptr,
}
```
Whenever a fiber yields or resumes, its active `context` (which may have been mutated via `context.allocator = ...`) is kept intact.

### B. Temporary Allocator Isolation
In Odin, `context.temp_allocator` relies on a ring-buffer arena. To prevent two interleaved fibers from corrupting each other's temporary memory:
* **Option 1 (Per-Fiber Temp Arena):** Allocate a lightweight 4KB/8KB temporary arena within the `Fiber` struct itself.
* **Option 2 (Frame-Scoped Reset):** Enforce that `free_all(context.temp_allocator)` is called at the boundary of top-level fiber execution.
* *Recommendation:* Assigning a dedicated `mem.Arena` to `fiber.stored_context.temp_allocator` provides complete memory isolation across fibers.

### C. Windows Thread Information Block (TIB / TEB) Preservation
On Windows x64, the OS stores thread stack bounds in the Thread Environment Block (`GS:[0x08]` `StackBase`, `GS:[0x10]` `StackLimit`, and `GS:[0x1478]` `DeallocationStack`).
* `asm_amd64.odin` loads the TEB self-pointer (`GS:[0x30]`) and saves/restores all three stack-bound fields inside the 272-byte Windows x64 context-switch frame.
* This guarantees that Win32/DirectX/C library calls, Structured Exception Handling (SEH), and >4 KB local stack probes (`__chkstk`) inside fibers always observe valid OS stack bounds.

---

## 6. Execution Flow Diagram

```
[ SCHEDULER THREAD ]                                    [ FIBER STACK ]
   │                                                         │
   │ 1. Picks next fiber from run queue                      │
   │ 2. fiber_context_switch(&sched_sp, fiber.saved_sp)      │
   ├─────────────────── PUSH SCHEDULER STATE ───────────────►│
   │                    SWAP %RSP                            │
   │◄────────────────── POP FIBER STATE ─────────────────────┤
   │                                                         │
   │                                                         │ 3. Resumes execution in fiber proc
   │                                                         │    (e.g., boss_attack_behavior)
   │                                                         │
   │                                                         │ 4. Calls wait_seconds(f, 2.0)
   │                                                         │ 5. fiber_context_switch(&fiber.saved_sp, sched_sp)
   ├─────────────────── PUSH FIBER STATE ───────────────────►│
   │                    SWAP %RSP                            │
   │◄────────────────── POP SCHEDULER STATE ─────────────────┤
   │                                                         │
   │ 6. Scheduler resumes loop; processes next game entity   │
```

---

## Summary of the Low-Level Contract

1. **Cycle Cost:** A full context switch requires only **~15–25 CPU cycles** (push/pop of registers + stack pointer swap), allowing tens of thousands of switches per frame.
2. **Deterministic Layout:** Stacks are aligned to **16 bytes** at all times.
3. **No Garbage Collection / No RC:** Variables declared in a fiber live on that fiber's stack and stay valid across yields without allocation overhead.
4. **Cross-Platform:** The architecture isolates ABI differences into two dedicated inline `asm` templates (`asm_context_switch_sysv` and `asm_context_switch_windows`), while sharing the exact same high-level scheduler.

# Scheduler & Fiber Tree Design Specification
**Focus:** Structured Concurrency, Coordinators (`sync` / `race`), Hierarchical Cancellation, and Deterministic Stack Scheduling.

---

## 1. Core Data Structures & Topology

The system is designed around zero-allocation execution during gameplay: fibers, stack memory, timer nodes, and concurrency coordinators are pooled and linked via **intrusive pointers**.

```
                           [ ENTITY / ROOT FIBER ]
                                      │ (first_child)
                                      ▼
                             [ FIBER: "Phase 1" ] ◄───────┐
                                      │ (first_child)     │ (next_sibling)
                         ┌────────────┴────────────┐      │
                         ▼                         ▼      │
                  [ FIBER: "Patrol" ] ──► [ FIBER: "Shoot" ]
                  (Coordinator: sync)     (Coordinator: sync)
```

### A. Fiber Status Enum
```odin
Fiber_Status :: enum u8 {
    Unused,            // In stack pool / free list
    Ready,             // In ready queue, ready to be dispatched
    Running,           // Currently active on the CPU
    Sleeping_Time,     // Sleeping in timer min-heap (wait)
    Sleeping_Steps,    // Sleeping in step queue (wait_steps / yield)
    Suspended_Join,    // Suspended waiting for children (sync / race) or async token
    Completed,         // Naturally finished execution
    Failed,            // Encountered error / explicitly failed via fail(f)
    Aborted,           // Cancelled by parent or sibling race winner
}
```

### B. The `Fiber` Structure
```odin
Fiber_Handle :: distinct u64

Fiber :: struct {
    // --- Execution Context & Stack ---
    handle:           Fiber_Handle,
    saved_sp:         rawptr,          // Saved stack pointer (%rsp)
    stack_base:       rawptr,          // Lowest memory address of stack
    stack_size:       uint,            // Allocated stack size (e.g. 32KB)
    stored_context:   runtime.Context, // Odin runtime context (allocators, etc.)
    status:           Fiber_Status,
    
    // --- Intrusive Tree Hierarchy (Structured Concurrency) ---
    parent:           ^Fiber,
    first_child:      ^Fiber,
    last_child:       ^Fiber,
    next_sibling:     ^Fiber,
    prev_sibling:     ^Fiber,
    child_count:      int,

    // --- Concurrency & Join Coordination ---
    join_coord:       ^Join_Coordinator, // If this fiber is a branch in a sync/race/rush
    join_coord_id:    u64,               // Generation ID of join_coord (prevents stale rush interference)
    active_coord:     Join_Coordinator,  // Embedded coordinator for when THIS fiber spawns children
    branch_index:     int,               // Index in parent's branch array

    // --- Wait / Wake Triggers ---
    clock_id:         Clock_ID,          // Target clock domain (default CLOCK_SIM = 0)
    wake_time:        f64,               // Target absolute timestamp for Sleeping_Time
    wake_step:        u64,               // Target step count for Sleeping_Steps
    heap_index:       int,               // Index in Timer Min-Heap (for O(log N) deletion on abort)
    ticker_interval:  f32,               // Built-in zero-drift ticker interval
    ticker_next_wake: f64,

    // --- User Entry & State ---
    entry_proc:       proc(f: ^Fiber, user_data: rawptr),
    user_data:        rawptr,
    user_fn:          rawptr,            // Function pointer for generic/value entry thunks
    payload_storage:  [FIBER_PAYLOAD_SIZE]byte, // Inline buffer for by-value parameters
    cleanups:         [MAX_FIBER_CLEANUPS]Fiber_Cleanup, // 16-slot LIFO defer stack executed on abort/finish
    cleanup_count:    int,

    // --- Isolated Temporary Allocator ---
    temp_arena:        mem.Arena,
    temp_arena_buffer: [TEMP_ARENA_SIZE]byte, // Private scratchpad per fiber

    // --- Diagnostics & Profiling ---
    debug_name:       string,
    start_time:       f64,
    stack_high_water: uint,            // For stack overflow detection
}
```

### C. The `Join_Coordinator` (Powers `sync`, `race`, and `rush`)
A coordinator synchronizes a group of child fibers spawned by a parent. It lives inside the parent's `Fiber` struct (`parent.active_coord`), requiring **zero heap allocations**.

```odin
Join_Kind :: enum u8 {
    Sync, // All children must finish; parent resumes when remaining == 0
    Race, // First child to succeed wins; immediately aborts all siblings; failures ignored unless all fail
    Rush, // First child to succeed wins; losers continue running in background (Verse rush)
}

Join_Coordinator :: struct {
    id:              u64,             // Monotonic coordinator generation ID
    kind:            Join_Kind,
    parent:          ^Fiber,
    total_branches:  int,
    active_branches: int,
    winner:          ^Fiber,          // Set in Race / Rush mode
    winner_index:    int,
    has_failed:      bool,            // True if any child failed in Sync mode
    completed:       bool,
}
```

---

## 2. Concurrency Coordinators: `sync`, `race`, and `rush`

### A. The `sync` Lifecycle (Parallel Join)
1. **Spawn:** Parent initializes its `active_coord` (`kind = .Sync`, `active_branches = N`).
2. **Link:** Parent spawns $N$ child fibers, setting each child's `join_coord = &parent.active_coord`.
3. **Suspend:** Parent suspends with `status = .Suspended_Join` and yields to the scheduler.
4. **Step:** Children execute across subsequent frames.
5. **Child Completion:** As each child finishes, it decrements `active_coord.active_branches`.
   * If a child fails: `has_failed = true`. If strict-fail is enabled, all remaining sibling fibers are aborted immediately.
6. **Resume:** When `active_branches == 0`, the scheduler moves the parent fiber from `.Suspended_Join` back to the **Ready Queue**.

```
[ Parent: fiber_sync(...) ]
       │
       ├── Spawn Child A ──┐
       ├── Spawn Child B ──┼── Both point to Parent's Join_Coordinator
       └── Suspends Parent │
                           ▼
                 Child A finishes (rem = 1)
                 Child B finishes (rem = 0) ──► Parent Wakes Up
```

### B. The `race` Lifecycle (First-to-Succeed Preemption)
1. **Spawn:** Parent initializes `active_coord` (`kind = .Race`, `active_branches = N`, `winner = nil`).
2. **Link & Suspend:** Parent spawns $N$ children and suspends with `.Suspended_Join`.
3. **First Success Wins:** The first child to finish with success (`status == .Completed`):
   * Sets `active_coord.winner = current_child`.
   * Sets `active_coord.completed = true`.
   * **Instantly aborts all competing sibling branches** linked to that coordinator.
   * Moves the parent fiber back to the **Ready Queue**.
4. **Failure Drop-Out:** If a child calls `fail(f)`, it drops out without winning. If all branches fail, parent resumes with `winner = nil` (`winner_index = -1`).
5. **Cleanup:** Aborted siblings are immediately removed from scheduler queues (timer heap, condition lists) and their stacks are recycled.

### C. The `rush` Lifecycle (First-to-Succeed Partial Join)
1. **Spawn:** Parent initializes `active_coord` (`kind = .Rush`, `active_branches = N`, `winner = nil`).
2. **Link & Suspend:** Parent spawns $N$ children and suspends with `.Suspended_Join`.
3. **First Success Resumes Parent:** When the first child succeeds:
   * Sets `active_coord.winner = current_child` and `active_coord.completed = true`.
   * **Detaches losing siblings:** Sets `child.join_coord = nil` on all remaining siblings so they no longer report to this coordinator.
   * **Losers continue in background:** Losers are NOT aborted; they keep executing concurrently as direct scoped children of the parent.
   * Moves the parent fiber back to the **Ready Queue**.
4. **Child Reaping:** If the parent later exits or is cancelled, `fiber_cleanup_and_recycle` drains the parent's `first_child` list and safely aborts all background children bottom-up.

---

## 3. Scheduler Architecture & Queues

```
┌────────────────────────────────────────────────────────────────────────┐
│                               SCHEDULER                                │
├────────────────────────────────────────────────────────────────────────┤
│ 1. Ready Queue        : [ Handle 1 ] -> [ Handle 4 ] -> [ Handle 7 ]   │
│    (O(1) Generational Array)                                           │
│                                                                        │
│ 2. Timer Min-Heap     : Wake Time Sorted Min-Heap per Clock Domain     │
│    (wait)               [ 0.15s: Fiber 2 ]                             │
│                        /                  \                            │
│              [ 0.80s: Fiber 3 ]      [ 1.20s: Fiber 5 ]                │
│                                                                        │
│ 3. Step Waiters       : Array of fibers waiting for specific steps     │
│    (wait_steps)         [ Target Step: 120, Fiber 6 ]                  │
└────────────────────────────────────────────────────────────────────────┘
```

### A. The `Scheduler` & `Clock_Domain` Structs
```odin
Clock_ID :: distinct int

CLOCK_INHERIT :: Clock_ID(-1)
CLOCK_SIM     :: Clock_ID(0)
CLOCK_REAL    :: Clock_ID(1)
CLOCK_PHYS    :: Clock_ID(2)

Clock_Domain :: struct {
    time:         f64,
    delta:        f32,
    steps:        u64,
    timer_heap:   [dynamic]^Fiber,
    step_waiters: [dynamic]^Fiber,
}

Scheduler :: struct {
    allocator:             mem.Allocator,
    ready_queue:           [dynamic]Fiber_Handle,
    clocks:                [MAX_CLOCKS]Clock_Domain,
    fiber_pool:            Fiber_Pool,
    scheduler_sp:          rawptr,
    current_fiber:         ^Fiber,
    watchdog_enabled:      bool,
    watchdog_max_slice_ms: f64,
}
```

### B. Multi-Domain Dispatch Loop Pipeline

The scheduler supports explicit clock progression and execution:
1. `clock_advance(sched, clock_id, dt, steps)`: Advances a specific clock domain timeline and wakes expired timers/steps.
2. `scheduler_run(sched)`: Dispatches all ready fibers in the FIFO queue.
3. `scheduler_step(sched, dt, clock_id)`: Convenience wrapper calling `clock_advance` followed by `scheduler_run`.

```
┌─────────────────────────────────────────────────────────────────────────┐
│ 1. clock_advance(sched, clock_id, dt, steps = 1):                       │
│    • Advance Clock_Domain[clock_id]: time += dt * scale, steps += steps │
│    • Wake Timer Min-Heap:                                               │
│      While root.wake_time <= clock.time -> pop to Ready Queue.          │
│    • Wake Step Waiters (in-place linear partition):                     │
│      For each waiter: if wake_step <= clock.steps -> move to Ready.     │
├─────────────────────────────────────────────────────────────────────────┤
│ 2. scheduler_run(sched):                                                │
│    • Zero-shift index cursor over Ready Queue:                          │
│      For i := 0; i < len(ready_queue); i += 1:                          │
│        f = resolve(ready_queue[i])                                      │
│        if f.status != .Ready do continue                                │
│        f.status = .Running                                              │
│        fiber_context_switch(&sched.scheduler_sp, f.saved_sp)            │
│        process_post_execution(f)                                        │
│      clear(&sched.ready_queue)                                          │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 4. Hierarchical Cancellation & Tree Invariants

### A. The Problem with Uncontrolled Fiber Aborts
If a parent fiber or an entity dies, child fibers might be sleeping in:
1. The **Timer Min-Heap**
2. The **Condition Watchlist**
3. The **Ready Queue**

If we only unlink the parent, orphan child fibers will wake up later and execute against freed memory.

### B. The Cascade Cancellation Protocol (`fiber_abort_tree`)
Cancellation is **recursive, bottom-up, and immediate**:

```odin
// Conceptual flow for aborting a fiber and its entire subtree
fiber_abort_tree :: proc(sched: ^Scheduler, root: ^Fiber) {
    // 1. Recursively abort all children first (Bottom-Up)
    child := root.first_child
    for child != nil {
        next := child.next_sibling
        fiber_abort_tree(sched, child)
        child = next
    }

    // 2. Remove root from scheduler clock domain queues
    cid := int(root.clock_id)
    if cid < 0 || cid >= MAX_CLOCKS do cid = 0
    c := &sched.clocks[cid]

    switch root.status {
    case .Ready:
        // Already marked aborted; ready dispatch loop skips aborted fibers
    case .Sleeping_Time:
        if root.heap_index >= 0 {
            clock_heap_remove(c, root.heap_index) // O(log N) using stored heap_index
        }
    case .Sleeping_Steps:
        for i in 0 ..< len(c.step_waiters) {
            if c.step_waiters[i] == root {
                unordered_remove(&c.step_waiters, i)
                break
            }
        }
    case .Suspended_Join, .Running, .Completed, .Failed, .Aborted, .Unused:
        // No queue removal required
    }

    // 3. If fiber is sitting in an intrusive synchronization Wait_Queue, safely unlink it in O(1)
    if root.current_wait_queue != nil {
        wait_queue_remove(root.current_wait_queue, root)
        root.current_wait_queue = nil
    }

    // 4. Execute registered LIFO defer cleanups (destructors) in reverse order
    for root.cleanup_count > 0 {
        root.cleanup_count -= 1
        c_hook := root.cleanups[root.cleanup_count]
        if c_hook.proc_ptr != nil {
            c_hook.proc_ptr(c_hook.user_data)
        }
    }

    // 5. Update status & reclaim stack memory
    root.status = .Aborted
    fiber_pool_recycle(&sched.fiber_pool, root)
}
```

### C. Fast $O(\log N)$ Timer Removal
Because `Fiber` caches its `heap_index`, when a fiber is aborted in a `race`, it is removed from the timer min-heap instantly in $O(\log N)$ time without scanning the heap array.

---

## 5. Stack Pool & Memory Management

### A. Memory Sizing & Canary Guard
* **Stack Size:** Fixed at **32 KB** per fiber (ideal for game logic, UI sequences, and deep AI trees).
* **Pool Slabs:** Stacks are allocated in contiguous 1MB memory blocks (32 stacks per slab).
* **Canary Protection:** The first 64 bytes of `stack_base` are initialized with a known magic bit pattern (`0xDEAD_BEEF_CAFE_BABE`). During diagnostics or when recycling, this watermark is verified to detect stack overflow.

```
┌─────────────────────────────────────────────────────────────┐ High Address
│ Initial Synthetic Stack Frame (Registers, Trampoline RIP)   │
├─────────────────────────────────────────────────────────────┤
│                                                             │
│                    ACTIVE FIBER STACK                       │
│                   (Grows Downward ▼)                        │
│                                                             │
├─────────────────────────────────────────────────────────────┤
│ Canary Guard Zone (64 Bytes: 0xDEAD_BEEF_CAFE_BABE)         │
└─────────────────────────────────────────────────────────────┘ Low Address (stack_base)
```

### B. Stack Recycling
When a fiber finishes (`.Completed`, `.Failed`, or `.Aborted`):
1. Its intrusive tree links (`parent`, `child`, `sibling`) are cleared.
2. Its `stored_context.temp_allocator` arena is reset to zero.
3. The `Fiber` struct and its stack are returned to the pool's free list in $O(1)$ time.

---

## Summary of the Design

| Feature | Old AST State-Machine | New Stackful Fiber Engine |
| :--- | :--- | :--- |
| **Control Flow** | Tagged-union graph (`seq`, `select`) | **Native Odin** (`if`, `for`, `switch`, locals) |
| **State Capture** | Manual `Rc(T)` payloads & destructors | **Native Stack Frame** (automatic lifetimes) |
| **`sync` / `race`** | AST evaluation & parent polling | **Zero-alloc Coordinators & Instant Preemption** |
| **Timer Lookups** | Frame-by-frame $O(N)$ linear scans | **$O(1)$ Wake & $O(\log N)$ Min-Heap** |
| **Cancellation** | Prone to orphan state leaks | **Guaranteed Hierarchical Subtree Unwinding** |

# High-Level API Design Specification
**Theme:** Direct imperative scripting, zero-boilerplate state capture, natural control flow (`for`, `if`, `defer`), and native SkookumScript concurrency (`sync`, `race`, `branch`).

---

## 1. The Core Mental Model

In this new architecture, gameplay code is written as **standard Odin procedures**. 
- **No AST tree-building (`seq`, `select`)**
- **No manual reference counting (`Rc_Header`, `rc_new`, `rc_dec`)**
- **No callback thunks**

Local variables live naturally on the fiber's stack and stay valid across yields. When a parent scope or entity dies, the scheduler automatically unwinds and reclaims the fiber hierarchy.

---

## 2. API Reference & Primitives

### A. Lifecycle & Scopes
Every coroutine can belong to a `Fiber_Scope` (e.g., embedded in an `Enemy` or `Player`). If the entity is destroyed, calling `scope_cancel` cancels all its active coroutines instantly.

```odin
// Spawn a detached or scoped root fiber (unified proc group)
spawn_ptr :: proc(sched: ^Scheduler, entry: proc(f: ^Fiber, data: ^$T), data: ^T, scope: ^Fiber_Scope = nil, name: string = "", clock: Clock_ID = CLOCK_SIM) -> Fiber_Handle
spawn_val :: proc(sched: ^Scheduler, entry: proc(f: ^Fiber, data: $T), data: T, scope: ^Fiber_Scope = nil, name: string = "", clock: Clock_ID = CLOCK_SIM) -> Fiber_Handle
spawn_nil :: proc(sched: ^Scheduler, entry: proc(f: ^Fiber), scope: ^Fiber_Scope = nil, name: string = "", clock: Clock_ID = CLOCK_SIM) -> Fiber_Handle
spawn     :: proc{spawn_ptr, spawn_val, spawn_nil} // Call spawn(...) for all three

// Cancel a specific fiber or an entire entity's scope
fiber_cancel  :: proc(sched: ^Scheduler, handle: Fiber_Handle)
scope_cancel  :: proc{scope_cancel_sched, scope_cancel_fiber}
scope_destroy :: proc{scope_destroy_sched, scope_destroy_fiber}
```

### B. Suspension & Timing Primitives
Suspends the calling fiber and yields execution back to the scheduler.

```odin
// Time-based waits
wait          :: proc(f: ^Fiber, seconds: f32)

// Step/frame-based waits
wait_steps    :: proc(f: ^Fiber, steps: int)
yield         :: proc(f: ^Fiber) // Equivalent to wait_steps(f, 1)

// Precision zero-drift interval ticking (fiber-owned, 100% Wasm-safe)
ticker_wait   :: proc(f: ^Fiber, interval_seconds: f32)
ticker_rebase :: proc(f: ^Fiber)
```

---

## 3. Structured Concurrency: `sync`, `race`, and `branch`

### A. Type-Safe `branch()` Helper
`branch` packages an Odin procedure and its parameter into a branch descriptor. Because it is polymorphic, it provides **100% compile-time type safety** with no manual casts.

```odin
// Creates a branch descriptor with strongly-typed payload (unified proc group)
branch_ptr :: proc(entry: proc(f: ^Fiber, data: ^$T), data: ^T, name: string = "", clock: Clock_ID = CLOCK_INHERIT) -> Branch_Desc
branch_val :: proc(entry: proc(f: ^Fiber, data: $T), data: T, name: string = "", clock: Clock_ID = CLOCK_INHERIT) -> Branch_Desc
branch_nil :: proc(entry: proc(f: ^Fiber), name: string = "", clock: Clock_ID = CLOCK_INHERIT) -> Branch_Desc
branch     :: proc{branch_ptr, branch_val, branch_nil}
```

### B. `sync` (Join All)
Spawns $N$ branches in parallel and suspends the parent fiber. **Resumes only when all branches finish.** Returns `true` if all succeeded, `false` if any failed via `fail(f)`.

```odin
sync :: proc(f: ^Fiber, branches: ..Branch_Desc) -> bool
```

### C. `race` (First to Succeed Wins)
Spawns $N$ branches in parallel. **The first branch to complete with success (`.Completed`) aborts all competing sibling branches immediately.** Branches that call `fail(f)` drop out without winning. Returns the index of the winning branch, or `-1` if all branches failed.

```odin
race :: proc(f: ^Fiber, branches: ..Branch_Desc) -> (winner_index: int)
```

### D. `rush` (First to Succeed Partial Join)
Spawns $N$ branches in parallel. Resumes the parent as soon as the first branch succeeds (`.Completed`), **without cancelling losing branches** (losers continue running concurrently in the background as scoped children of the parent).

```odin
rush :: proc(f: ^Fiber, branches: ..Branch_Desc) -> (winner_index: int)
```

### E. `fallback` (Sequential Priority Execution)
Executes branches sequentially in priority order ($A \rightarrow B \rightarrow C$). Stops at the first branch that succeeds. If a branch calls `fail(f)`, execution cascades to the next branch.

```odin
fallback :: proc(f: ^Fiber, branches: ..Branch_Desc) -> (succeeded: bool, winning_index: int)
```

### F. `branch_scoped` (Parent-Bound Fire-and-Forget)
Spawns a child task that runs concurrently in the background without suspending the parent (Verse `branch:`). If the parent completes, fails, or is cancelled, all scoped branches are automatically aborted bottom-up.

```odin
branch_scoped :: proc{branch_scoped_nil, branch_scoped_ptr, branch_scoped_val, branch_scoped_desc}
```

### G. `yield_now` (In-Frame Cooperative Timeslice)
Relinquishes the CPU timeslice to other ready fibers in the current frame without advancing the clock tick (Verse `Sleep(0.0)`).

```odin
yield_now :: proc(f: ^Fiber)
```

### H. Shared-Context Combinator Helpers (`sync_with`, `race_with`, `rush_with`, `fallback_with`)
Eliminates boilerplate `branch(...)` wrappers when all branches operate on a shared context pointer (e.g. `^Boss`, `^Player`). Uses an inline 16-slot stack buffer fast-path for 100% zero dynamic allocation.

```odin
sync_with     :: proc(f: ^Fiber, ctx: ^$T, procs: ..proc(f: ^Fiber, ctx: ^T)) -> bool
race_with     :: proc(f: ^Fiber, ctx: ^$T, procs: ..proc(f: ^Fiber, ctx: ^T)) -> (winner_index: int)
rush_with     :: proc(f: ^Fiber, ctx: ^$T, procs: ..proc(f: ^Fiber, ctx: ^T)) -> (winner_index: int)
fallback_with :: proc(f: ^Fiber, ctx: ^$T, procs: ..proc(f: ^Fiber, ctx: ^T)) -> (succeeded: bool, winning_index: int)
```

### I. Pre-Built Branch Constructors (`branch_signal`, `branch_wait`)
Allows directly passing signals and timers as racing or syncing branches without creating anonymous lambdas.

```odin
branch_signal        :: proc(sig: ^Signal, name: string = "") -> Branch_Desc
branch_sticky_signal :: proc(sig: ^Sticky_Signal, name: string = "") -> Branch_Desc
branch_wait          :: proc(seconds: f32, name: string = "", clock: Clock_ID = CLOCK_INHERIT) -> Branch_Desc
```

### J. Interruptible & Time-Bounded Combinators (`with_signal`, `with_timeout`)
Runs a task until completion or aborts immediately if a signal fires or a timeout expires.

```odin
with_signal        :: proc{with_signal_nil, with_signal_ptr, with_signal_val, with_signal_branch}               // returns Signal_Outcome (.Completed, .Interrupted, .Failed)
with_sticky_signal :: proc{with_sticky_signal_nil, with_sticky_signal_ptr, with_sticky_signal_val, with_sticky_signal_branch} // returns Signal_Outcome
with_timeout       :: proc{with_timeout_nil, with_timeout_ptr, with_timeout_val, with_timeout_branch}           // returns Timeout_Outcome (.Completed, .Timed_Out, .Failed)
```

### K. Verse-Style Typed Task Futures (`Task(T)` & `spawn_task`)
Lightweight, True-ZII future container backed by `Sticky_Event(T)` with zero dynamic allocation. Spawns an asynchronous worker whose return value is automatically delivered to the task container; any fiber can await the result even after the worker fiber has finished and recycled.

```odin
Task :: struct($T: typeid) {
    handle: Fiber_Handle,
    result: Sticky_Event(T),
}

task_init     :: proc(task: ^Task($T), handle: Fiber_Handle = 0)
task_complete :: proc{task_complete_sched, task_complete_fiber}
task_await    :: proc(f: ^Fiber, task: ^Task($T)) -> (val: T, ok: bool)
task_is_ready :: proc(task: ^Task($T)) -> bool
spawn_task    :: proc{spawn_task_sched_nil, spawn_task_sched_ptr, spawn_task_sched_val, spawn_task_fiber_nil, spawn_task_fiber_ptr, spawn_task_fiber_val}
```

---

## 4. Gameplay Code: Before vs. After

### Example 1: Wizard Ranged Attack (Telegraph $\rightarrow$ Shoot)

#### Old AST Approach:
```odin
// Required: Struct definition, rc_new, rc_dec, weak wrapper, thunking, nested sync/wait/run
Payload :: struct { game: ^Game_World, id: int }
p := rc_new(Payload{game, enemy_id})
defer rc_dec(p)

res := weak(
    seq(
        sync(
            run(proc(p: ^Payload) -> bool {
                if e := find_enemy(p.game, p.id); e != nil do e.telegraph_timer = 0.8
                return true
            }, p),
            wait(0.8),
        ),
        run(proc(p: ^Payload) -> bool {
            e := find_enemy(p.game, p.id)
            if e == nil do return true
            dir := linalg.normalize(p.game.player.pos - e.pos)
            spawn_fireball(p.game, e.pos, dir)
            return true
        }, p),
    ),
    is_alive,
    p,
)
```

#### New Fiber Approach:
```odin
wizard_attack :: proc(f: ^Fiber, ctx: ^Enemy_Ctx) {
    enemy := find_enemy(ctx.game, ctx.enemy_id)
    if enemy == nil do return

    // 1. Show telegraph and wait
    enemy.telegraph_timer = 0.8
    wait(f, 0.8)

    // 2. Shoot (State is preserved on the stack!)
    enemy = find_enemy(ctx.game, ctx.enemy_id)
    if enemy == nil do return

    dir := linalg.normalize(ctx.game.player.pos - enemy.pos)
    spawn_fireball(ctx.game, enemy.pos, dir)
}

// Spawning:
spawn(sched, wizard_attack, &enemy_ctx, scope = &enemy.scope)
```

---

### Example 2: Elite Charge Attack with Guaranteed Cancellation Cleanup (`fiber_defer`)

In stackful coroutines, when a fiber is cancelled externally (e.g. by losing a `race` or when its `Fiber_Scope` is destroyed upon entity death), its execution is not resumed on the CPU—its stack is recycled directly into the pool. Therefore, **native Odin `defer` does NOT run on external abort**.

To guarantee that resources are cleaned up regardless of whether a fiber returns naturally or is aborted mid-flight, use `coroutine.fiber_defer(f, cleanup_proc, user_data)`:

```odin
elite_charge_behavior :: proc(f: ^Fiber, ctx: ^Enemy_Ctx) {
    // 1. Wait until a charge slot is available
    for ctx.game.active_charges >= 2 {
        yield(f)
    }
    ctx.game.active_charges += 1

    // Register cleanup hook: guaranteed to run on return, fail, OR external cancellation!
    coroutine.fiber_defer(f, proc(ctx: ^Enemy_Ctx) {
        ctx.game.active_charges -= 1
        if e := find_enemy(ctx.game, ctx.enemy_id); e != nil {
            e.speed = 100.0 // Reset to base speed
        }
    }, ctx)

    enemy := find_enemy(ctx.game, ctx.enemy_id)
    if enemy == nil do return

    // 2. Perform Dash
    orig_speed := enemy.speed
    enemy.speed *= 3.5

    wait(f, 1.0) // Dash duration (if aborted by stun/death here, fiber_defer executes!)

    // 3. Normal completion: restore speed and cancel cleanup hook
    enemy.speed = orig_speed
    ctx.game.active_charges -= 1
    coroutine.fiber_defer_cancel(f)
}
```

---

### Example 3: The Complete Multi-Phase Boss AI

This demonstrates SkookumScript-style hierarchical concurrency. It runs simultaneous loops in parallel, switches phases based on health thresholds, and triggers visual cinematics with zero AST nodes.

```odin
boss_ai_timeline :: proc(f: ^Fiber, boss: ^Boss) {
    center_x := WW() / 2

    // ==========================================
    // PHASE 1: Attack and Patrol until HP < 400
    // ==========================================
    race(f,
        // Trigger condition to end Phase 1 (straight-line condition polling)
        branch(proc(f: ^Fiber, b: ^Boss) {
            for b.health >= 400 {
                yield(f)
            }
        }, boss, "Wait HP < 400"),

        // Active Phase 1 behaviors (both run simultaneously)
        branch(proc(f: ^Fiber, b: ^Boss) {
            sync(f,
                branch(boss_patrol_loop, b, "Patrol Sub-loop"),
                branch(boss_spiral_shoot_loop, b, "Spiral Shoot Sub-loop"),
            )
        }, boss, "Phase 1 Combat"),
    )

    // ==========================================
    // PHASE 2: Shield Charge & Super Explosion
    // ==========================================
    // 1. Center the boss (user-defined lerp helper using delta_time(f) + yield(f))
    lerp_f32(f, &boss.pos_x, boss.pos_x, center_x, 1.0)

    // 2. Charge shield + shake camera simultaneously
    boss.shield_active = true
    sync(f,
        branch(proc(f: ^Fiber, game: ^Game_World) {
            apply_camera_shake(f, game, 15.0)
        }, boss.game),
        branch(proc(f: ^Fiber, b: ^Boss) {
            lerp_f32(f, &b.shield_power, 0.0, 1.0, 0.5)
            lerp_f32(f, &b.visual_scale, 1.0, 1.6, 1.5)
            wait(f, 0.5)
        }, boss),
    )

    // 3. Discharge radial burst & disable shield
    spawn_radial_bullet_burst(boss, count = 24)
    boss.shield_active = false
    boss.shield_power = 0.0

    // ==========================================
    // PHASE 3: Enraged Rapid Fire Loop
    // ==========================================
    lerp_f32(f, &boss.visual_scale, 1.6, 1.3, 0.6)
    sync(f,
        branch(boss_rapid_fire_loop, boss, "Rapid Targeted Fire"),
        branch(boss_ring_fire_loop, boss, "Periodic Ring Pulse"),
    )
}

// Subroutines are just standard infinite loops!
boss_patrol_loop :: proc(f: ^Fiber, boss: ^Boss) {
    center_x := WW() / 2
    for {
        lerp_f32(f, &boss.pos_x, center_x, center_x + 200.0, 3.0)
        wait(f, 0.5)
        lerp_f32(f, &boss.pos_x, center_x + 200.0, center_x - 200.0, 6.0)
        wait(f, 0.5)
        lerp_f32(f, &boss.pos_x, center_x - 200.0, center_x, 3.0)
    }
}

boss_spiral_shoot_loop :: proc(f: ^Fiber, boss: ^Boss) {
    for {
        wait(f, 1.5)
        spawn_spiral_projectiles(boss)
    }
}
```

---

## 5. Summary of API Improvements

| Feature | Old AST State-Machine API | New Stackful Fiber API |
| :--- | :--- | :--- |
| **Code Style** | Tree assembly (`seq`, `select`, `loop`) | **Standard imperative Odin** (`for`, `if`, `defer`) |
| **Loops** | `loop(seq(...))` wrapper | `for { ... wait(f, 1.0) }` |
| **State Retention** | Manual heap allocations via `rc_new(Payload)` | **Native local variables on stack** |
| **Cleanup / Destructors** | Custom callback wrappers in `Rc_Header` | **Native `defer` (normal return) & `fiber_defer` (abort-safe)** |
| **`sync` / `race`** | Nested node combinators | `sync(f, branch(...), branch(...))` |
| **Entity Lifetime** | Fragile `weak(..., is_alive)` polling | `scope_cancel(&sched, &entity.scope)` |

---

# 6. Modern Architectural Expansions

### A. Indexed `Clock_Domain` Architecture (`clocks: [MAX_CLOCKS]Clock_Domain`)
Instead of baking hardcoded simulation, real-time, and tick clocks with duplicated API procedures (`wait_real`, `wait_ticks`, `spawn_real`), the scheduler maintains an array of generic, orthogonal clock domains (`MAX_CLOCKS :: #config(CORO_MAX_CLOCKS, 8)`; `CLOCK_SIM = 0`, `CLOCK_REAL = 1`, `CLOCK_PHYS = 2`, `CLOCK_INHERIT = -1`):
1. **Per-Domain State (`Clock_Domain`)**: Each domain has its own `time: f64`, `delta: f32`, `steps: u64`, `time_scale: f32`, `timer_heap: [dynamic]^Fiber`, and `step_waiters: [dynamic]^Fiber`.
2. **Fiber Clock Affinity (`f.clock_id`)**: Every fiber executes within a specific `Clock_ID`. Calling `wait(f, seconds)`, `wait_steps(f, count)`, `yield(f)`, or `ticker_wait(f, interval_seconds)` automatically schedules against `sched.clocks[f.clock_id]`.
3. **Hierarchical Inheritance**: Child branches spawned via `sync()`, `race()`, `rush()`, or `fallback()` automatically inherit `parent.clock_id` when `desc.clock_id == CLOCK_INHERIT`, or can override their clock domain explicitly (`branch(..., clock = CLOCK_REAL)`).
4. **Independent Advancement**: Host game loops advance any clock domain independently with `clock_advance(&sched, clock_id, dt)` and drain ready fibers with `scheduler_run(&sched)` (or use the convenience `scheduler_step(&sched, dt)` which advances `CLOCK_SIM` and runs).

### B. $O(\log N)$ Intrusive Min-Heap Timers
- Each `Clock_Domain` maintains an $O(\log N)$ min-heap (`timer_heap`) for time-sleeping fibers.
- Sleeping fibers store their cached `heap_index: int`, allowing $O(\log N)$ cancellation and removal without linear scans.

### C. Minimal Verse / SkookumScript Core vs. Optional `coroutine/sync` Package
- **Core Package (`package coroutine`)**: Focused strictly on multi-ISA stack switching, slab/guard-page memory pools, structured concurrency combinators (`sync`, `race`, `rush`, `fallback`, `with_timeout`, `with_signal`, `with_sticky_signal`, `fail`), `Fiber_Scope`, unified `Event(T)` / `Signal :: Event(struct{})`, `Sticky_Event(T)` / `Sticky_Signal`, child-scoped `Task(T)`, and cancellation-aware `Async_Future(T)` / `Async_Token :: Async_Future(struct{})`. Internal pool/heap/scheduler helpers are encapsulated via `@(private="package")`.
- **Optional Sync Subpackage (`sync/` — `package coroutine_sync`)**: Houses Go/OS-style concurrency primitives (`Fiber_Mutex`, `with_mutex`, `mutex_lock_timeout`, `Fiber_Semaphore`, `with_semaphore`, `semaphore_acquire_timeout`, `Channel(T)` ring-buffer CSP channels, `chan_select_recv`, and `Thread_Channel(T)` bounded MPSC cross-thread channels), keeping the core runtime minimal while preserving full CSP, lock, and cross-thread streaming primitives.

### D. Inline 128-Byte By-Value Payloads (`spawn_val` / `branch_val`)
- Transient parameters are copied into `fiber.payload_storage: [FIBER_PAYLOAD_SIZE]byte`, validated via `#assert(size_of(T) <= FIBER_PAYLOAD_SIZE)`.
- Eliminates dangling stack pointers when spawning from transient procedures without dynamic heap allocations.

### E. Pure Concurrency Primitives (`fiber_join`, `Event(T)` / `Signal`, `Async_Future(T)` / `Async_Token`)
- **Dynamic Task Join (`fiber_join(f, handle)`)**: Allows any fiber to await the terminal completion of an independent task handle (returning `true` on `.Completed` and `false` on abort/failure).
- **Unified Multicast Broadcast (`Event(T)` & `Signal :: Event(struct{})`)**: 1-to-many publish-subscribe mechanism that broadcasts typed data (or zero-size signals) across decoupled systems in a single step with zero heap allocations.
- **Cancellation-Aware Cross-Thread Async Bridge (`Async_Future(T)`, `Async_Token`, `await_async`, `branch_async`)**: Allows background OS worker threads to deliver typed results (`async_complete(&fut, val)`) or fail (`async_fail(&fut)`) atomically without locking the cooperative scheduler, while automatically setting `async_is_cancelled(&fut)` whenever the awaiting fiber is aborted, timed out, or torn down during `scheduler_destroy`.

### F. Loading-Screen Pre-Warming & Diagnostics (`scheduler_prewarm`, `Pool_Stats`)
- **`scheduler_prewarm(sched, count)`**: Pre-allocates slab capacity during loading screens or boot, guaranteeing zero mid-game allocation spikes.
- **`scheduler_pool_stats(sched)` & Introspection**: Provides real-time pool metrics (active fibers, free stacks, memory in KB) and $O(1)$ generational slot queries (`fiber_is_alive`, `fiber_status`).

### G. 100% Pure Structured Concurrency & POSIX Guard Page Parity (`Fiber_Scope`, `race`, `mprotect`)
- **100% Pure Structured Concurrency**: Hierarchical lifetimes are managed via `Fiber_Scope` (`scope_cancel`, `scope_wait`), and status preemption (EMP, Stun, Phase transitions) is managed via `race` + `Signal` / `rush` or `scope_cancel`.
- **POSIX Hardware Guard Page Parity**: Linux and macOS allocate memory slabs via `posix.mmap` and configure the bottom 4KB page with `posix.mprotect(PROT_NONE)`, providing identical hardware MMU crash trapping to Windows `VirtualAlloc` + `PAGE_NOACCESS`.

### H. Infinite Loop Watchdog & Safety Harness (`docs/guides/GUIDE_FOOTGUNS.md`)
- **Debug Infinite Loop Watchdog**: Scheduler measures wall-clock time of each fiber slice in debug builds (`when ODIN_DEBUG`), panicking immediately with fiber handle and debug name if a fiber runs > 100ms without yielding.
- **Footguns Prevention Guide**: Documented in [`docs/guides/GUIDE_FOOTGUNS.md`](guides/GUIDE_FOOTGUNS.md).

### I. Zero-Shift Dispatch & Hardware Cache Physics (`docs/tech/TECH_MEMORY.md`, `docs/guides/GUIDE_PERFORMANCE.md`)
- **Zero-Shift Ready Queue Index Cursor**: Replaces $O(N^2)$ `pop_front` dynamic slice shifting with an $O(N)$ linear index cursor (`for i := 0; i < len(ready_queue); i += 1`), concluding with an $O(1)$ `clear(&sched.ready_queue)`.
- **In-Place Linear Waiter Partitioning**: Waking `step_waiters` uses a single-pass `write_idx` filter that streams through contiguous memory with maximum L1/L2 cache prefetching efficiency.

### J. Centralized Configuration, Packed Generational Handles & Intrusive Futex Queues ([`docs/tech/TECH_SDS_AND_HANDLES.md`](tech/TECH_SDS_AND_HANDLES.md))
- **Centralized Compile-Time Configuration (`config.odin`)**: All engine tunables (stack sizes, slab counts, payload capacities, temporary arenas, canaries, and `MAX_CLOCKS`) are unified using Odin's `#config` directive.
- **Packed Generational Handles ($O(1)$ Direct Slot Resolution)**: `Fiber_Handle` packs `u32 slot_index | u32 generation` into a 64-bit integer for $O(1)$ direct array index lookups with 100% ABA and use-after-free protection.
- **Intrusive Waiter Queues (OS Kernel / Futex Pattern)**: Synchronization primitives (`Event(T)`/`Signal` in core, plus `Fiber_Mutex`, `Fiber_Semaphore`, `Channel(T)` in `sync/`) embed doubly-linked intrusive links inside `Fiber` (`next_waiter`, `prev_waiter`). Delivers 100% zero heap allocations, unbounded waiter capacity, true Zero Is Initialization (ZII), and $O(1)$ in-place node removals (`wait_queue_remove`).
