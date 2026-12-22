// SPDX-License-Identifier: GPL-3.0-or-later

// ARMv8.0-A regression tests for the guest FEAT_LSE emulator and fault-contained LL/SC helpers.
// Covers every LSE atomic family, width, ordering form, CAS/CASP, register results, contention,
// HWCAP gating, and correct propagation of guest memory faults.
#include <asm/hwcap.h>
#include <signal.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>

#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#ifndef HWCAP_ATOMICS
#define HWCAP_ATOMICS (1UL << 8)
#endif

#include "../../kernel/isa_compat.h"
#include "../../kernel/loader.h"
#include "../../kernel/signals.h"
#include "../../kernel/vm.h"

static bool g_override_hwcap = false;
static unsigned long g_fake_hwcap = 0;

extern "C" unsigned long __real_getauxval(unsigned long type);
extern "C" unsigned long __wrap_getauxval(unsigned long type) {
  if (g_override_hwcap && type == AT_HWCAP) return g_fake_hwcap;
  return __real_getauxval(type);
}

namespace idroid {
uint32_t g_log_mask = 0;

void logf(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
}

[[noreturn]] void fatal(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
  abort();
}

namespace vm {
bool write_code(uint64_t, const void*, size_t, bool) { return false; }
}  // namespace vm

namespace loader {
void patch_pacga(uint64_t, uint32_t) {}
bool is_pacga_branch(uint64_t, uint32_t) { return false; }
}  // namespace loader
}  // namespace idroid

using namespace idroid;

static unsigned failures = 0;
static void check(bool ok, const char* what) {
  if (!ok) {
    fprintf(stderr, "FAIL %s\n", what);
    ++failures;
  }
}

static void fault_handler(int sig, siginfo_t* info, void* ctx) {
  auto* uc = static_cast<ucontext_t*>(ctx);
  const uint64_t pc = uc->uc_mcontext.pc;
  if ((sig == SIGSEGV || sig == SIGBUS) &&
      pc >= reinterpret_cast<uint64_t>(idroid_guest_word_fault_lo) &&
      pc < reinterpret_cast<uint64_t>(idroid_guest_word_fault_hi)) {
    isa_compat::note_lse_memory_fault(sig, info->si_code,
                                     reinterpret_cast<uint64_t>(info->si_addr));
    uc->uc_mcontext.pc = reinterpret_cast<uint64_t>(idroid_guest_word_recover);
    return;
  }
  signal(sig, SIG_DFL);
}

static uint8_t* map_guest_region(size_t len) {
  for (uint64_t addr = 0x200000000ull; addr + len < vm::guest_hi(); addr += 0x1000000ull) {
    void* p = mmap(reinterpret_cast<void*>(addr), len, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
    if (p != MAP_FAILED) return static_cast<uint8_t*>(p);
  }
  fatal("could not map LSE test guest pages");
}

static constexpr uint32_t enc_rmw(unsigned size, unsigned op, unsigned acquire, unsigned release,
                                  unsigned rs, unsigned rn, unsigned rt, bool swap = false) {
  return (size << 30) | 0x38200000u | (acquire << 23) | (release << 22) |
         ((swap ? 1u : 0u) << 15) | (op << 12) | (rs << 16) | (rn << 5) | rt;
}

static constexpr uint32_t enc_cas(unsigned size, unsigned acquire, unsigned release,
                                  unsigned rs, unsigned rn, unsigned rt) {
  return (size << 30) | 0x08a07c00u | (acquire << 22) | (rs << 16) |
         (release << 15) | (rn << 5) | rt;
}

static constexpr uint32_t enc_casp(unsigned size, unsigned acquire, unsigned release,
                                   unsigned rs, unsigned rn, unsigned rt) {
  return (size << 30) | 0x08207c00u | (acquire << 22) | (rs << 16) |
         (release << 15) | (rn << 5) | rt;
}

static bool run_insn(uint32_t* code, ucontext_t& uc, uint32_t insn) {
  *code = insn;
  uc.uc_mcontext.pc = reinterpret_cast<uint64_t>(code);
  return isa_compat::emulate(&uc);
}

static uint64_t width_mask(unsigned size) {
  return size == 3 ? UINT64_MAX : ((1ull << (8u << size)) - 1);
}

static int64_t sign_value(uint64_t v, unsigned size) {
  if (size == 3) return static_cast<int64_t>(v);
  const unsigned bits = 8u << size;
  return static_cast<int64_t>(v << (64 - bits)) >> (64 - bits);
}

static uint64_t rmw_expected(unsigned op, unsigned size, uint64_t old, uint64_t value) {
  const uint64_t mask = width_mask(size);
  old &= mask;
  value &= mask;
  switch (op) {
    case 0: return (old + value) & mask;
    case 1: return old & ~value & mask;
    case 2: return (old ^ value) & mask;
    case 3: return (old | value) & mask;
    case 4: return sign_value(old, size) > sign_value(value, size) ? old : value;
    case 5: return sign_value(old, size) < sign_value(value, size) ? old : value;
    case 6: return old > value ? old : value;
    case 7: return old < value ? old : value;
    case 8: return value;
    default: return old;
  }
}

static uint64_t read_width(const void* p, unsigned size) {
  uint64_t value = 0;
  memcpy(&value, p, 1u << size);
  return value;
}
static void write_width(void* p, unsigned size, uint64_t value) {
  memcpy(p, &value, 1u << size);
}

static constexpr unsigned long kOtherHwcap =
    HWCAP_JSCVT | HWCAP_PACA | HWCAP_PACG | HWCAP_LRCPC | HWCAP_ILRCPC |
    HWCAP_SHA3 | HWCAP_SHA512 | HWCAP_DIT | HWCAP_SB;

int main() {
  struct sigaction sa{};
  sa.sa_sigaction = fault_handler;
  sa.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigemptyset(&sa.sa_mask);
  if (sigaction(SIGSEGV, &sa, nullptr) != 0 || sigaction(SIGBUS, &sa, nullptr) != 0)
    fatal("sigaction failed");

  const size_t page = vm::kPage;
  uint8_t* base = map_guest_region(4 * page);
  auto* code = reinterpret_cast<uint32_t*>(base);
  uint8_t* rw = base + 0x1000;
  uint8_t* ro = base + 2 * page;
  uint8_t* none = base + 3 * page;

  // With native HWCAP_ATOMICS, the compatibility handler must leave LSE instructions alone.
  g_override_hwcap = true;
  g_fake_hwcap = kOtherHwcap | HWCAP_ATOMICS;
  isa_compat::init();
  {
    ucontext_t uc{};
    uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(rw);
    uc.uc_mcontext.regs[1] = 1;
    const uint64_t before = 7;
    memcpy(rw, &before, sizeof before);
    check(!run_insn(code, uc, enc_rmw(3, 0, 1, 1, 1, 0, 2)),
          "native-LSE host does not emulate LDADDAL");
    check(read_width(rw, 3) == before, "native-LSE gate leaves memory untouched");
  }

  // Armv8.0 host: every LSE encoding family is software-emulated.
  g_fake_hwcap = kOtherHwcap;
  isa_compat::init();

  const uint64_t old_values[4] = {0x80, 0x8001, 0x80000001u, 0x8000000000000001ull};
  const uint64_t operands[4] = {0x7f, 0x7fff, 0x7fffffffu, 0x7fffffffffffffffull};

  // All eight LDOP operations plus SWP, each width and all four A/L combinations.
  for (unsigned size = 0; size < 4; ++size) {
    for (unsigned op = 0; op <= 8; ++op) {
      for (unsigned order = 0; order < 4; ++order) {
        const uint64_t initial = old_values[size] & width_mask(size);
        const uint64_t operand = operands[size] & width_mask(size);
        write_width(rw + 128, size, initial);
        ucontext_t uc{};
        uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(rw + 128);
        uc.uc_mcontext.regs[1] = operand;
        uc.uc_mcontext.regs[2] = 0xaaaaaaaaaaaaaaaaull;
        const uint32_t insn = enc_rmw(size, op == 8 ? 0 : op, order & 1, order >> 1,
                                      1, 0, 2, op == 8);
        const uint64_t pc = reinterpret_cast<uint64_t>(code);
        const bool ok = run_insn(code, uc, insn);
        const uint64_t want = rmw_expected(op, size, initial, operand);
        check(ok && uc.uc_mcontext.pc == pc + 4, "LDOP/SWP handled and advances PC");
        check(read_width(rw + 128, size) == want, "LDOP/SWP writes the correct atomic value");
        check(uc.uc_mcontext.regs[2] == initial, "LDOP/SWP returns zero-extended old value");
      }
    }
  }

  // ST aliases use XZR/WZR as the discarded result register.
  {
    uint64_t initial = 9;
    memcpy(rw + 256, &initial, sizeof initial);
    ucontext_t uc{};
    uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(rw + 256);
    uc.uc_mcontext.regs[1] = 5;
    const uint64_t pc = reinterpret_cast<uint64_t>(code);
    check(run_insn(code, uc, enc_rmw(3, 0, 0, 0, 1, 0, 31)) &&
              uc.uc_mcontext.pc == pc + 4 && read_width(rw + 256, 3) == 14,
          "STADD alias discards the old value and still updates memory");
  }

  // CAS byte/half/word/doubleword, success and mismatch, all ordering combinations.
  for (unsigned size = 0; size < 4; ++size) {
    for (unsigned order = 0; order < 4; ++order) {
      for (unsigned mismatch = 0; mismatch < 2; ++mismatch) {
        const uint64_t initial = old_values[size] & width_mask(size);
        const uint64_t expected = mismatch ? (initial ^ 1u) : initial;
        const uint64_t desired = 0x123456789abcdef0ull & width_mask(size);
        write_width(rw + 384, size, initial);
        ucontext_t uc{};
        uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(rw + 384);
        uc.uc_mcontext.regs[1] = expected;
        uc.uc_mcontext.regs[2] = desired;
        const uint64_t pc = reinterpret_cast<uint64_t>(code);
        const bool ok = run_insn(code, uc, enc_cas(size, order & 1, order >> 1, 1, 0, 2));
        check(ok && uc.uc_mcontext.pc == pc + 4, "CAS handled and advances PC");
        check(uc.uc_mcontext.regs[1] == initial, "CAS returns the observed old value in Rs");
        check(read_width(rw + 384, size) == (mismatch ? initial : desired),
              "CAS changes memory only when expected matches");
      }
    }
  }

  // CASP W-pairs and X-pairs, with all A/L forms and both compare outcomes.
  for (unsigned size = 0; size < 2; ++size) {
    for (unsigned order = 0; order < 4; ++order) {
      for (unsigned mismatch = 0; mismatch < 2; ++mismatch) {
        uint64_t initial0 = size ? 0x0123456789abcdefull : 0x89abcdefu;
        uint64_t initial1 = size ? 0xfedcba9876543210ull : 0x76543210u;
        const uint64_t desired0 = size ? 0x1111222233334444ull : 0x33334444u;
        const uint64_t desired1 = size ? 0xaaaabbbbccccddddull : 0xccccdddd;
        uint64_t mem[2] = {initial0, initial1};
        memcpy(rw + 512, mem, size ? 16 : 8);
        ucontext_t uc{};
        uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(rw + 512);
        uc.uc_mcontext.regs[2] = mismatch ? (initial0 ^ 1u) : initial0;
        uc.uc_mcontext.regs[3] = initial1;
        uc.uc_mcontext.regs[4] = desired0;
        uc.uc_mcontext.regs[5] = desired1;
        const uint64_t pc = reinterpret_cast<uint64_t>(code);
        const bool ok = run_insn(code, uc, enc_casp(size, order & 1, order >> 1, 2, 0, 4));
        uint64_t after[2]{};
        memcpy(after, rw + 512, size ? 16 : 8);
        check(ok && uc.uc_mcontext.pc == pc + 4, "CASP handled and advances PC");
        check(uc.uc_mcontext.regs[2] == initial0 && uc.uc_mcontext.regs[3] == initial1,
              "CASP returns both observed values");
        check(after[0] == (mismatch ? initial0 : desired0) &&
                  after[1] == (mismatch ? initial1 : desired1),
              "CASP updates both words atomically on compare match only");
      }
    }
  }

  // A heavily contended LDADDAL X operation must not lose increments.
  {
    constexpr unsigned threads = 4, iterations = 10000;
    uint64_t counter = 0;
    const uint32_t insn = enc_rmw(3, 0, 1, 1, 1, 0, 31);
    *code = insn;
    std::atomic<unsigned> thread_failures{0};
    std::vector<std::thread> workers;
    for (unsigned n = 0; n < threads; ++n) {
      workers.emplace_back([&] {
        ucontext_t uc{};
        uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(&counter);
        uc.uc_mcontext.regs[1] = 1;
        for (unsigned i = 0; i < iterations; ++i) {
          uc.uc_mcontext.pc = reinterpret_cast<uint64_t>(code);
          if (!isa_compat::emulate(&uc)) {
            ++thread_failures;
            return;
          }
        }
      });
    }
    for (auto& worker : workers) worker.join();
    check(thread_failures.load() == 0 && counter == uint64_t(threads) * iterations,
          "contended LDADDAL increments remain atomic");
  }

  // A fault while the helper accesses guest memory must be recoverable and reported to
  // the outer SIGILL path as the original guest SIGSEGV/SIGBUS, not as an illegal opcode.
  memcpy(ro, old_values + 3, sizeof(uint64_t));
  if (mprotect(ro, page, PROT_READ) != 0 || mprotect(none, page, PROT_NONE) != 0)
    fatal("mprotect failed");
  {
    ucontext_t uc{};
    uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(none);
    uc.uc_mcontext.regs[1] = 1;
    check(!run_insn(code, uc, enc_rmw(3, 0, 1, 1, 1, 0, 2)),
          "unmapped LSE operand is not reported as successfully emulated");
    int sig = 0, code_value = 0;
    uint64_t address = 0;
    const bool got = isa_compat::take_lse_memory_fault(&sig, &code_value, &address);
    check(got && (sig == SIGSEGV || sig == SIGBUS) && address == reinterpret_cast<uint64_t>(none),
          "unmapped LSE operand preserves its guest memory-fault address");
  }
  {
    ucontext_t uc{};
    uc.uc_mcontext.regs[0] = reinterpret_cast<uint64_t>(ro);
    uc.uc_mcontext.regs[1] = 1;
    check(!run_insn(code, uc, enc_rmw(3, 0, 1, 1, 1, 0, 2)),
          "read-only LSE destination is fault-contained");
    int sig = 0, code_value = 0;
    uint64_t address = 0;
    const bool got = isa_compat::take_lse_memory_fault(&sig, &code_value, &address);
    check(got && (sig == SIGSEGV || sig == SIGBUS) && address == reinterpret_cast<uint64_t>(ro),
          "read-only LSE destination preserves its guest memory-fault address");
  }

  // Unallocated encodings are not swallowed by the LSE decoder.
  {
    ucontext_t uc{};
    const uint64_t pc = reinterpret_cast<uint64_t>(code);
    check(!run_insn(code, uc, 0xffffffffu) && uc.uc_mcontext.pc == pc,
          "unrecognized instruction remains unhandled");
  }

  munmap(base, 4 * page);
  if (failures) {
    fprintf(stderr, "%u LSE test(s) failed\n", failures);
    return 1;
  }
  puts("all LSE tests passed");
  return 0;
}
