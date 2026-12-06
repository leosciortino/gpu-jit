.amdgcn_target "amdgcn-amd-amdhsa--gfx942"
.text
.globl jit
.p2align 8
.type jit,@function
jit:
  // kernarg pointer arrives in s[0:1]. Only lane zero writes memory.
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
  // The jump also flushes internal instruction buffers after the invalidate.
  s_swappc_b64 s[8:9], s[4:5] 
  // Payload returned with the result in s12.
  v_mov_b32 v0, s6 // s6 and s7 hold the output pointer
  v_mov_b32 v1, s7 // see above
  v_mov_b32 v2, s12 // result of payload op
  global_store_dword v[0:1], v2, off // store into output pointer
  s_waitcnt 0 // wait for store to complete.
  s_endpgm
.Lend:
.size jit, .Lend-jit
.rodata
.p2align 6
.amdhsa_kernel jit
  .amdhsa_group_segment_fixed_size 0
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 32
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_system_sgpr_workgroup_id_x 0
  .amdhsa_system_vgpr_workitem_id 0
  .amdhsa_next_free_vgpr 4
  .amdhsa_accum_offset 4
  .amdhsa_next_free_sgpr 16
.end_amdhsa_kernel
.amdgpu_metadata
---
amdhsa.version: [1, 2]
amdhsa.kernels:
  - .name: jit
    .symbol: jit.kd
    .kernarg_segment_size: 32
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 0
    .private_segment_fixed_size: 0
    .wavefront_size: 64
    .sgpr_count: 16
    .vgpr_count: 4
    .max_flat_workgroup_size: 64
    .args:
      - { .name: code, .size: 8, .offset: 0, .value_kind: global_buffer, .address_space: global }
      - { .name: output, .size: 8, .offset: 8, .value_kind: global_buffer, .address_space: global }
      - { .name: a, .size: 4, .offset: 16, .value_kind: by_value }
      - { .name: b, .size: 4, .offset: 20, .value_kind: by_value }
      - { .name: instruction, .size: 4, .offset: 24, .value_kind: by_value }
      - { .name: return_instruction, .size: 4, .offset: 28, .value_kind: by_value }
...
.end_amdgpu_metadata
