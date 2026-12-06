#include "payload.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <hip/hip_runtime.h>
#include <hsa/hsa.h>
#include <hsa/hsa_ext_amd.h>

#define HIP(call)                                                                                                      \
        do {                                                                                                           \
                auto e = (call);                                                                                       \
                if (e != hipSuccess) {                                                                                 \
                        std::fprintf (stderr, "%s: %s\n", #call, hipGetErrorString (e));                               \
                        std::exit (1);                                                                                 \
                }                                                                                                      \
        } while (0)
#define HSA(call)                                                                                                      \
        do {                                                                                                           \
                auto e = (call);                                                                                       \
                if (e != HSA_STATUS_SUCCESS) {                                                                         \
                        const char *msg = nullptr;                                                                     \
                        hsa_status_string (e, &msg);                                                                   \
                        std::fprintf (stderr, "%s: %s\n", #call, msg ? msg : "HSA error");                             \
                        std::exit (1);                                                                                 \
                }                                                                                                      \
        } while (0)

struct Allocation {
        void *code = nullptr;
};

static hsa_status_t allocate_code (hsa_amd_memory_pool_t pool, void *data)
{
        hsa_amd_segment_t segment;
        bool allowed        = false;
        hsa_status_t status = hsa_amd_memory_pool_get_info (pool, HSA_AMD_MEMORY_POOL_INFO_SEGMENT, &segment);
        if (status != HSA_STATUS_SUCCESS)
                return status;
        if (segment != HSA_AMD_SEGMENT_GLOBAL)
                return HSA_STATUS_SUCCESS;
        status = hsa_amd_memory_pool_get_info (pool, HSA_AMD_MEMORY_POOL_INFO_RUNTIME_ALLOC_ALLOWED, &allowed);
        if (status != HSA_STATUS_SUCCESS || !allowed)
                return status;
        auto *allocation = static_cast<Allocation *> (data);
        status = hsa_amd_memory_pool_allocate (pool, 4096, HSA_AMD_MEMORY_POOL_EXECUTABLE_FLAG, &allocation->code);
        if (status == HSA_STATUS_SUCCESS)
                return HSA_STATUS_INFO_BREAK;
        std::fprintf (stderr, "Executable allocation rejected by pool (status 0x%x)\n", unsigned (status));
        return HSA_STATUS_SUCCESS; // Try the next global pool.
}

int main (int argc, char **argv)
{
        if (argc > 3 || (argc > 2 && std::strcmp (argv[2], "hsa") != 0 && std::strcmp (argv[2], "hip") != 0)) {
                std::fprintf (stderr, "Usage: %s [code-object [hsa|hip]]\n", argv[0]);
                return 2;
        }
        const bool use_hip = argc > 2 && std::strcmp (argv[2], "hip") == 0;
        // Preserve allocation diagnostics even if instruction fetch faults later.
        std::setvbuf (stdout, nullptr, _IONBF, 0);
        HIP (hipInit (0));
        HIP (hipSetDevice (0));
        hipDeviceProp_t props{};
        HIP (hipGetDeviceProperties (&props, 0));
        if (std::strncmp (props.gcnArchName, "gfx942", 6) != 0) {
                std::fprintf (stderr, "Requires gfx942 (MI300); found %s\n", props.gcnArchName);
                return 1;
        }
        std::printf ("Device: %s (%s)\n", props.name, props.gcnArchName);
        HSA (hsa_init ());
        uint32_t *output = nullptr;
        HIP (hipMalloc (&output, sizeof (*output)));
        Allocation allocation;
        if (use_hip) {
                HIP (hipMalloc (&allocation.code, 4096));
        } else {
                // Find the owning HSA agent of HIP's actual device allocation.
                hsa_amd_pointer_info_t info{};
                info.size = sizeof (info);
                HSA (hsa_amd_pointer_info (output, &info, nullptr, nullptr, nullptr));
                auto status = hsa_amd_agent_iterate_memory_pools (info.agentOwner, allocate_code, &allocation);
                if (status != HSA_STATUS_INFO_BREAK && status != HSA_STATUS_SUCCESS)
                        HSA (status);
                if (!allocation.code) {
                        std::fprintf (
                                stderr,
                                "No executable allocation available; this test needs ROCr executable-pool support.\n");
                        return 1;
                }
                HSA (hsa_amd_agents_allow_access (1, &info.agentOwner, nullptr, allocation.code));
        }
        std::printf (
                "Code allocation: %s, 4096 bytes at %p\n", use_hip ? "hipMalloc" : "HSA executable", allocation.code);
        hipModule_t module;
        hipFunction_t kernel;
        HIP (hipModuleLoad (&module, argc > 1 ? argv[1] : "build/jit.hsaco"));
        HIP (hipModuleGetFunction (&kernel, module, "jit"));

        struct alignas (8) Args {
                void *code;
                uint32_t *output;
                uint32_t a, b, instruction, ret;
        } args{allocation.code, output, 17, 25, kAdd, kReturn};

        static_assert (sizeof (Args) == 32);
        // Reuse the SAME code address. Alternate the opcode as well as operands.
        // Cross-dispatch tests check execution/results; dispatch itself may invalidate
        // caches, so these do not isolate the necessity of s_icache_inv.
        for (unsigned i = 0; i < 100; ++i) {
                const bool add    = (i % 2) == 0;
                args.a            = 17 + i;
                args.b            = 25 + 3 * i;
                args.instruction  = add ? kAdd : kXor;
                uint32_t expected = add ? args.a + args.b : args.a ^ args.b;
                HIP (hipMemset (output, 0xa5, sizeof (*output)));
                size_t size    = sizeof (args);
                void *config[] = {HIP_LAUNCH_PARAM_BUFFER_POINTER,
                                  &args,
                                  HIP_LAUNCH_PARAM_BUFFER_SIZE,
                                  &size,
                                  HIP_LAUNCH_PARAM_END};
                HIP (hipModuleLaunchKernel (kernel, 1, 1, 1, 64, 1, 1, 0, nullptr, nullptr, config));
                HIP (hipDeviceSynchronize ());
                uint32_t actual;
                HIP (hipMemcpy (&actual, output, sizeof (actual), hipMemcpyDeviceToHost));
                uint32_t emitted[2];
                HIP (hipMemcpy (emitted, allocation.code, sizeof (emitted), hipMemcpyDeviceToHost));
                if (actual != expected || emitted[0] != args.instruction || emitted[1] != kReturn) {
                        std::fprintf (stderr,
                                      "FAIL iteration %u: result %u expected %u; code %08x %08x\n",
                                      i,
                                      actual,
                                      expected,
                                      emitted[0],
                                      emitted[1]);
                        return 1;
                }
                if (i < 2)
                        std::printf ("%u %s %u = %u; emitted [%08x %08x]\n",
                                     args.a,
                                     add ? "+" : "xor",
                                     args.b,
                                     actual,
                                     emitted[0],
                                     emitted[1]);
        }
        std::puts ("PASS: 100 GPU emit / invalidate / jump / return checks");
        HIP (hipModuleUnload (module));
        if (use_hip)
                HIP (hipFree (allocation.code));
        else
                HSA (hsa_amd_memory_pool_free (allocation.code));
        HIP (hipFree (output));
        HSA (hsa_shut_down ());
}
