#set document(title: "Executing GPU-Written Code on the AMD MI300A", author: ("Leo Sciortino", "David Yue"))
#set page(paper: "us-letter", margin: (x: 1in, y: 0.85in))
#set text(size: 11.5pt, lang: "en")
#set par(leading: 0.65em)
#text(size: 19pt, weight: "bold")[Executing GPU-Written Code on the AMD MI300A] \
Leo Sciortino and David Yue · CS 6475 Advanced Compilers

== Project goal

We asked whether a running GPU kernel could write a native function into memory, call it, and use its result before returning control to the CPU. This is one requirement for a GPU-side just-in-time (JIT) compiler. We chose a two-instruction function so that we could verify both the code the GPU wrote and the value it returned.

== Experiment and results

The CPU requested executable GPU memory through AMD’s Heterogeneous System Architecture (HSA) runtime. It then launched a kernel with two operands and the instruction words for an arithmetic operation and a return. The GPU wrote the eight-byte function, waited for the write to complete, invalidated its instruction cache, and called the function. On the first launch, the function added 17 and 25 and returned 42 to the calling kernel.

On the MI300A, all 100 launches passed. We reused the same code address, alternated between addition and bitwise exclusive OR, and changed the operands each time. After every launch, the CPU checked the two instruction words in memory and compared the GPU result with its own calculation. Changing the operation made it possible to detect execution of an earlier version of the function.

== What we learned

An early prototype selected among precompiled GPU functions. It demonstrated a device-side call, but it could not test whether the GPU could execute instructions it had just written. The native-code experiment answered that question for the MI300A. A full compiler remains future work: our assembler encoded the instructions at build time, and the CPU chose the operation for each launch. One question also remains about caching. Each rewrite occurred in a separate launch, so the experiment could not isolate the effect of explicitly invalidating the instruction cache.

== Use of AI

We used an AI assistant to investigate AMD runtime documentation, develop the early device-function prototype and an executable-memory allocation probe, and trace the final assembly. It also helped revise our slides and draft this report. The execution results came from the MI300A run.
