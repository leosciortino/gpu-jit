#import "@preview/touying:0.8.0": *
#import themes.simple: *

#show: simple-theme.with(aspect-ratio: "16-9")
#set text(size: 16pt)
#show raw: set text(size: 13pt)

#let asm(code) = block(
  width: 100%,
  inset: 10pt,
  radius: 4pt,
  fill: rgb("#eaf0f6"),
  stroke: rgb("#d0dce9"),
  text(fill: rgb("#14304d"), raw(code, block: true)),
)

#title-slide[
  = GPU-Side JIT on AMD MI300A
  #align(center)[
    Executing instructions written by a running GPU kernel \
    Leo Sciortino & David Yue | Advanced Compilers
  ]
]

== Can a running kernel call code it just wrote?

A host-side JIT can specialize a GPU kernel on the CPU and submit it for execution. We asked whether a wave on the MI300A could write a short function and call it before its own dispatch ends.

- *Build time:* The gfx942 assembler encodes three instructions from `payload.s`. The build saves the words as `kAdd`, `kXor`, and `kReturn`.
- *Launch time:* The CPU selects add or XOR and supplies the operands and instruction words.
- *During the dispatch:* The GPU writes the selected words, calls the function, and stores its result.

== The generated function

For the first call, the caller puts 17 in `s10` and 25 in `s11`. The entire function occupies eight bytes.

```asm
s_add_u32 s12, s10, s11
s_setpc_b64 s[8:9]
```

The caller and function agree on a register convention. The add leaves 42 in `s12`. The return restores the 64-bit program counter from the pair of 32-bit scalar registers `s[8:9]`.

== Host setup and kernel arguments

The host requests a 4 KiB executable allocation from the GPU’s HSA memory pool and a separate four-byte result buffer. It passes this 32-byte argument record to the caller kernel.

```c
struct alignas (8) Args {
        void *code; // 8 bytes
        uint32_t *output; // 8 bytes
        uint32_t a, b, instruction, ret; // 4 * 4 = 16 bytes
}
```

`code` and `output` identify the two buffers. `a` and `b` vary on each launch. `instruction` selects the arithmetic operation, and `ret` holds the fixed return instruction.

== One wave writes one function

The host launches one workgroup of 64 threads, exactly one gfx942 wave. All lanes share the program counter and scalar registers.

```asm
s_mov_b64 exec, 1 // set the wave mask, only lane 0 executes.
```

The execution mask leaves lane 0 active for vector instructions. This gives the program a single writer for the code and result buffers. The scalar instructions still execute once for the wave.

== Load the 32-byte argument record

The kernel receives the argument address in `s[0:1]`. Three loads unpack the record in the same order as the host struct.

```asm
s_mov_b64 exec, 1 // set the wave mask, only lane 0 executes.
s_load_dwordx4 s[4:7], s[0:1], 0 // 4 * 32 = 128
s_load_dwordx2 s[10:11], s[0:1], 16 // 2 * 32 = 64
s_load_dwordx2 s[14:15], s[0:1], 24 // 2 * 32 = 64 , Total = 32 bytes = sizeof(args)
s_waitcnt 0                         // waits for all loads to complete
```

The first load reads both pointers. The next two read the operands and instruction words. The wait makes those values available before their first use.

== Prepare the store

The global store takes its address and data from vector registers. Lane 0 gets the code address in `v[0:1]` and the two instruction words in `v[2:3]`.

```asm
s_mov_b64 exec, 1 // set the wave mask, only lane 0 executes.
s_load_dwordx4 s[4:7], s[0:1], 0 // 4 * 32 = 128
s_load_dwordx2 s[10:11], s[0:1], 16 // 2 * 32 = 64
s_load_dwordx2 s[14:15], s[0:1], 24 // 2 * 32 = 64 , Total = 32 bytes = sizeof(args)
s_waitcnt 0                         // waits for all loads to complete
v_mov_b32 v0, s4                    // s4 and s5 is the executable code pointer (ptr is 64 bits)
v_mov_b32 v1, s5                    // (see above)
v_mov_b32 v2, s14                   // s14 is the add/xor instruction payload
v_mov_b32 v3, s15                   // s15 is the return instruction payload
```

== Write the eight-byte function

One store writes the arithmetic instruction followed by the return. The wait at the bottom completes the outstanding store before the wave prepares to fetch those bytes as instructions.

```asm
s_mov_b64 exec, 1 // set the wave mask, only lane 0 executes.
s_load_dwordx4 s[4:7], s[0:1], 0 // 4 * 32 = 128
s_load_dwordx2 s[10:11], s[0:1], 16 // 2 * 32 = 64
s_load_dwordx2 s[14:15], s[0:1], 24 // 2 * 32 = 64 , Total = 32 bytes = sizeof(args)
s_waitcnt 0                         // waits for all loads to complete
v_mov_b32 v0, s4                    // s4 and s5 is the executable code pointer (ptr is 64 bits)
v_mov_b32 v1, s5                    // (see above)
v_mov_b32 v2, s14                   // s14 is the add/xor instruction payload
v_mov_b32 v3, s15                   // s15 is the return instruction payload
// Emit two actual instructions to executable memory.
global_store_dwordx2 v[0:1], v[2:3], off // writes the op, ret instruction to the 
// On gfx942 this waits for stores to reach L2.
s_waitcnt 0 // wait for global store
```

== Prepare instruction fetch

The bytes reached memory through a data store. The final instruction below invalidates the instruction cache before control transfers to the rewritten address.

```asm
s_mov_b64 exec, 1 // set the wave mask, only lane 0 executes.
s_load_dwordx4 s[4:7], s[0:1], 0 // 4 * 32 = 128
s_load_dwordx2 s[10:11], s[0:1], 16 // 2 * 32 = 64
s_load_dwordx2 s[14:15], s[0:1], 24 // 2 * 32 = 64 , Total = 32 bytes = sizeof(args)
s_waitcnt 0                         // waits for all loads to complete
v_mov_b32 v0, s4                    // s4 and s5 is the executable code pointer (ptr is 64 bits)
v_mov_b32 v1, s5                    // (see above)
v_mov_b32 v2, s14                   // s14 is the add/xor instruction payload
v_mov_b32 v3, s15                   // s15 is the return instruction payload
// Emit two actual instructions to executable memory.
global_store_dwordx2 v[0:1], v[2:3], off // writes the op, ret instruction to the 
// On gfx942 this waits for stores to reach L2.
s_waitcnt 0 // wait for global store
s_icache_inv // invalidate instruction cache
```

== Call the function and retrieve its result

The call saves the address of the next caller instruction in `s[8:9]` and jumps to `code`. The generated return restores that address, so execution resumes at the first move below the call.

```asm
s_icache_inv // invalidate instruction cache
// The jump also flushes internal instruction buffers after the invalidate.
s_swappc_b64 s[8:9], s[4:5] 
// Payload returned with the result in s12.
v_mov_b32 v0, s6 // s6 and s7 hold the output pointer
v_mov_b32 v1, s7 // see above
v_mov_b32 v2, s12 // result of payload op
global_store_dword v[0:1], v2, off // store into output pointer
s_waitcnt 0 // wait for store to complete.
```

== What the MI300A run established

*100 of 100 checks passed* in the reported run using the HSA executable allocation.

- Each launch reused the same code address. Even iterations selected add, odd iterations selected XOR, and both operands changed each time.
- After each launch, the host checked the two emitted words and the arithmetic result. Together these checks cover what the GPU wrote and what the call returned.
- Each rewrite started in a fresh dispatch. Dispatch itself may affect the instruction cache, so this result leaves open whether explicit invalidation is necessary for repeated calls within one dispatch.

== From this experiment to a GPU-side compiler

The prototype demonstrates that a running wave can write native instructions, call them, and resume. Today the host chooses among instruction words assembled at build time.

The next compiler step is to move that choice onto the GPU: read a small expression, select operations and registers, and encode the function there. Rewriting and calling a second version within the same dispatch would test the cache behavior that a persistent compiler needs.
