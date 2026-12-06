# Minimal MI300A GPU JIT experiment

The GPU writes two machine instructions into a separately allocated executable
buffer, executes `s_waitcnt 0; s_icache_inv`, then calls that buffer using
`s_swappc_b64`. The generated code adds two SGPRs into `s12`, then returns with
`s_setpc_b64`. The caller writes `s12` to host-readable output.

`jit.s` is the caller kernel. `payload.s` supplies instruction encodings through
the gfx942 assembler (no handwritten encoding constants). `main.cpp` allocates
executable memory with `HSA_AMD_MEMORY_POOL_EXECUTABLE_FLAG` and launches one
64-lane wave; only lane zero performs memory operations.

## Build and run

Requires ROCm headers/runtime supporting the executable memory pool allocation
flag; the default installation here is `/opt/rocm/core-10.1`.

```sh
make -j2
make disassemble
# Run inside an allocated MI300A compute-node session:
make test       # HSA executable allocation (default)
make test-hip   # ordinary hipMalloc allocation
```

Override the installation with `make ROCM=/path/to/rocm`. The target is gfx942.
Both test targets limit the host process to 30 seconds. They run in separate
processes and use the identical kernel and 100 result/byte checks. `test-hip`
changes only the code-buffer allocation and matching free to `hipMalloc` and
`hipFree`; it does not request executable permissions. A pass establishes that
ordinary HIP allocation works for this experiment on the tested configuration.
An instruction-fetch permission failure may instead surface as a GPU fault.

The harness makes 100 sequential launches, reusing the same code buffer and
alternating add and XOR instructions with changing operands. It checks both
results and emitted words. The first add should produce `17 + 25 = 42`.
Cross-dispatch repetitions do not establish whether the explicit invalidation
is necessary: dispatch may itself invalidate instruction caches. This is a
minimal execution experiment, not a full cache-coherence validation.

## Validation in this workspace

- Built host executable and gfx942 code object successfully with ROCm core-10.1.
- Checked disassembly and code-object argument metadata. The add payload is
  `800c0b0a be801d08`; XOR replaces the first word with `880c0b0a`.
- Attempted `make test`; runtime stopped at
  `hipInit(0): no ROCm-capable device is detected`.
- This session has no `/dev/kfd` or `/dev/dri`. `flux resource list` and
  `flux jobs` both fail with `Unable to connect to Flux: Operation not permitted`.

The user subsequently ran `make test` on an AMD Instinct MI300A
(`gfx942:sramecc+:xnack-`) and reported all 100 checks passing. The new
`make test-hip` variant still needs execution on that node.

## ISA details

The caller reserves all SGPRs used by the payload and retains the return PC in
`s[8:9]`. On gfx942, `s_waitcnt 0` waits for the emitted global stores to reach
L2. `s_icache_inv` invalidates L1 instruction cache, and the following jump
satisfies the documented requirement to invalidate internal instruction buffers.

Reference: [AMD MI300 ISA](https://www.amd.com/content/dam/amd/en/documents/instinct-tech-docs/instruction-set-architectures/amd-instinct-mi300-cdna3-instruction-set-architecture.pdf),
sections on instruction buffers, wait counters, `S_ICACHE_INV`, and scalar PC
instructions. The HSA executable allocation path passed on the user’s MI300A; the ordinary
HIP allocation variant remains to be checked.
