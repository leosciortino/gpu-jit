ROCM ?= /opt/rocm/core-10.1
LLVM := $(ROCM)/llvm/bin
HIPCC := $(ROCM)/bin/hipcc

.PHONY: all test test-hip clean disassemble
all: build/jit-test build/jit.hsaco

build:
	mkdir -p $@
build/payload.o: payload.s | build
	$(LLVM)/clang -target amdgcn-amd-amdhsa -mcpu=gfx942 -c $< -o $@
build/payload.bin: build/payload.o
	$(LLVM)/llvm-objcopy --only-section=.text -O binary $< $@
build/payload.h: build/payload.bin
	python3 -c 'import pathlib,struct; b=pathlib.Path("$<").read_bytes(); assert len(b)==12; w=struct.unpack("<3I",b); pathlib.Path("$@").write_text("constexpr unsigned kAdd=0x%08x, kXor=0x%08x, kReturn=0x%08x;\n" % w)'
build/jit.o: jit.s | build
	$(LLVM)/clang -target amdgcn-amd-amdhsa -mcpu=gfx942 -c $< -o $@
build/jit.hsaco: build/jit.o
	$(LLVM)/ld.lld -shared $< -o $@
build/jit-test: main.cpp build/payload.h
	$(HIPCC) --offload-arch=gfx942 -std=c++17 -Wall -Wextra -Ibuild $< -L$(ROCM)/lib -Wl,-rpath,$(ROCM)/lib -lhsa-runtime64 -o $@
test: all
	timeout 30s ./build/jit-test build/jit.hsaco
test-hip: all
	timeout 30s ./build/jit-test build/jit.hsaco hip
disassemble: all
	$(LLVM)/llvm-objdump -d --mcpu=gfx942 build/jit.hsaco build/payload.o
clean:
	rm -rf build
