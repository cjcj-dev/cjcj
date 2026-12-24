// Calls each Cangjie case through csr_call and checks its result, the callee-saved
// registers seen by C, and the values the Cangjie caller kept live across the case.
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef int64_t (*csr_fn)(int64_t, int64_t, int64_t);

#if defined(__x86_64__)
#define CSR_LIST(X) X(rbx) X(rbp) X(r12) X(r13) X(r14) X(r15) X(rsp)
#elif defined(__aarch64__)
#define CSR_LIST(X) X(x19) X(x20) X(x21) X(x22) X(x23) X(x24) X(x25) X(x26) X(x27) X(x28) X(x29) X(x30) X(sp)
#endif
#define NAME(r) #r,
#define DECLARE(r) int64_t csr_break_##r(int64_t, int64_t, int64_t);
#define ENTRY(r) csr_break_##r,

struct csr_state { uint64_t expect[13], actual[13]; } csr_state;
_Static_assert(sizeof(csr_state.expect) == 104, "layout shared with csr_call.S");
int64_t csr_call(csr_fn, int64_t, int64_t, int64_t);
int64_t csr_break_none(int64_t, int64_t, int64_t);
CSR_LIST(DECLARE)

static const char *const csr_names[] = {CSR_LIST(NAME)};
static const csr_fn csr_breaks[] = {CSR_LIST(ENTRY)};
enum { CSR_COUNT = sizeof(csr_names) / sizeof(*csr_names), LIVE = 6 };

static uint64_t live[LIVE];
static unsigned live_checks, live_errors, failures, calls;

// Two complementary patterns, so that no register can match by holding a constant.
static void plant(uint64_t flip) {
    for (int i = 0; i < 13; i++) csr_state.expect[i] = (0x5A5A00C5A5A50001u + 0x0101010101010101u * (unsigned)i) ^ flip;
    memset(csr_state.actual, 0, sizeof csr_state.actual);
    for (int i = 0; i < LIVE; i++) live[i] = (0x3C3C0077C3C30001u + 0x1010101010101010u * (unsigned)i) ^ flip;
}

static unsigned broken(void) {
    unsigned mask = 0;
    for (int i = 0; i < CSR_COUNT; i++) mask |= (unsigned)(csr_state.expect[i] != csr_state.actual[i]) << i;
    return mask;
}

int64_t csr_live(int64_t i) { return (int64_t)live[i]; }

void csr_live_check(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f) {
    int64_t got[LIVE] = {a, b, c, d, e, f};
    live_checks++;
    if (memcmp(got, live, sizeof got)) live_errors++;
}

static void check(const char *name, csr_fn entry, int id, int64_t a, int64_t b, int64_t want) {
    for (int pass = 0; pass < 2; pass++) {
        plant(pass ? ~(uint64_t)0 : 0);
        live_checks = live_errors = 0;
        int64_t got = csr_call(entry, id, a, b);
        unsigned mask = broken();
        calls++;
        if (got == want && !mask && live_checks == 1 && !live_errors) continue;
        failures++;
        printf("FAIL %s(%#llx, %#llx): result %#llx, want %#llx; live checks %u, errors %u;", name,
               (unsigned long long)a, (unsigned long long)b, (unsigned long long)got, (unsigned long long)want,
               live_checks, live_errors);
        for (int i = 0; i < CSR_COUNT; i++)
            if (mask >> i & 1)
                printf(" %s=%#llx want %#llx;", csr_names[i], (unsigned long long)csr_state.actual[i],
                       (unsigned long long)csr_state.expect[i]);
        putchar('\n');
    }
}

// Each break must be reported for its own register and no other.
int32_t csr_self_check(void) {
    int bad = 0;
    for (int i = -1; i < CSR_COUNT; i++) {
        for (int pass = 0; pass < 2; pass++) {
            plant(pass ? ~(uint64_t)0 : 0);
            int64_t got = csr_call(i < 0 ? csr_break_none : csr_breaks[i], 42, 0, 0);
            unsigned mask = broken(), want = i < 0 ? 0 : 1u << i;
            const char *name = i < 0 ? "none" : csr_names[i];
            if (mask != want || got != 42) {
                bad++;
                printf("FAIL self-check %s: mask %#x, want %#x, result %lld\n", name, mask, want, (long long)got);
            } else if (!pass) {
                printf(i < 0 ? "clean callee: no mismatch\n" : "broken %s: mismatch detected\n", name);
            }
        }
    }
    // The same for the values a Cangjie caller keeps live.
    plant(0);
    live_errors = 0;
    csr_live_check(csr_live(0), csr_live(1), csr_live(2), csr_live(3), csr_live(4), csr_live(5));
    bad += live_errors != 0;
    csr_live_check(csr_live(0), csr_live(1), csr_live(2), ~csr_live(3), csr_live(4), csr_live(5));
    bad += live_errors != 1;
    printf("self-check: %s\n", bad ? "FAILED" : "ok");
    fflush(stdout);
    return bad != 0;
}

// Case numbers index `cases` in cases.cj.
#define CSR_DEPTH 20000
enum { MUL_LOW, MUL_HIGH, ALLOCATE, LARGE_FRAME, EXCEPTIONS, RECURSE, RECURSE_THREAD, F64_I64, F64_U64, F64_I32, F32_I64, F64_LOOP };

static int64_t bits64(double x) { int64_t b; memcpy(&b, &x, 8); return b; }
static int64_t bits32(float x) { uint32_t b; memcpy(&b, &x, 4); return b; }

static int64_t large_frame(int64_t a, int64_t b) {
    uint64_t v[512], acc = (uint64_t)b;
    for (int i = 0; i < 512; i++) v[i] = (uint64_t)a * (uint64_t)i + (uint64_t)b;
    for (int round = 0; round < 8; round++)
        for (int i = 0; i < 512; i++) {
            v[i] = v[i] * 31 + v[(i * 7 + round) & 511];
            acc ^= v[i];
        }
    return (int64_t)acc;
}

static int64_t recurse(int64_t n, int64_t seed) {
    uint64_t r = (uint64_t)seed;
    for (int64_t i = 1; i <= n; i++) r = (r * 31) ^ (uint64_t)i;
    return (int64_t)r;
}

int32_t csr_run(csr_fn entry) {
    static const uint64_t words[] = {0, 1, 2, 0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF,
                                     0x00000000FFFFFFFF, 0xFFFFFFFF00000000, 0x123456789ABCDEF0, 0xFEDCBA9876543211};
    enum { WORDS = sizeof(words) / sizeof(*words) };
    for (int i = 0; i < WORDS; i++)
        for (int j = 0; j < WORDS; j++) {
            unsigned __int128 p = (unsigned __int128)words[i] * words[j];
            check("mul_low", entry, MUL_LOW, (int64_t)words[i], (int64_t)words[j], (int64_t)(uint64_t)p);
            check("mul_high", entry, MUL_HIGH, (int64_t)words[i], (int64_t)words[j], (int64_t)(uint64_t)(p >> 64));
        }

    for (int64_t n = 1; n <= 2001; n += 500) check("allocate", entry, ALLOCATE, n, 7, n * (n - 1) / 2 + 7 * n);
    check("large_frame", entry, LARGE_FRAME, 3, 5, large_frame(3, 5));
    check("large_frame", entry, LARGE_FRAME, -9, 1ll << 40, large_frame(-9, 1ll << 40));
    // One finally per frame, and two for the catch and rethrow half way.
    for (int64_t depth = 2; depth <= 64; depth *= 2) check("exceptions", entry, EXCEPTIONS, depth, 11, 11000 + depth + 1 + 100);
    check("recurse", entry, RECURSE, 100, 1, recurse(100, 1));
    check("recurse", entry, RECURSE, CSR_DEPTH, 2, recurse(CSR_DEPTH, 2));
    check("recurse_thread", entry, RECURSE_THREAD, CSR_DEPTH, 3, recurse(CSR_DEPTH, 3));

    const double two31 = 0x1p31, two63 = 0x1p63, two64 = 0x1p64;
    const double values[] = {0.0, -0.0, 0.5, -0.5, 0.9999999999999999, -0.9999999999999999, -1.0, 1.5, -1.5, 0x1p-1074,
                             0x1p53, -0x1p53, two31 - 1, two31 - 0.5, two31, -two31, -two31 - 0.5, -two31 - 1,
                             nextafter(two63, 0), two63, nextafter(two63, INFINITY), -two63, nextafter(-two63, 0),
                             nextafter(-two63, -INFINITY), nextafter(two64, 0), two64, 0x1.fffffffffffffp1023,
                             -0x1.fffffffffffffp1023, INFINITY, -INFINITY, NAN, -NAN};
    const int64_t threw = 0x7E57ED;
    for (unsigned i = 0; i < sizeof(values) / sizeof(*values); i++) {
        double x = values[i];
        check("f64_i64", entry, F64_I64, bits64(x), threw, x >= -two63 && x < two63 ? (int64_t)x : threw);
        check("f64_u64", entry, F64_U64, bits64(x), threw, x > -1.0 && x < two64 ? (int64_t)(uint64_t)x : threw);
        check("f64_i32", entry, F64_I32, bits64(x), threw, x > -two31 - 1 && x < two31 ? (int32_t)x : threw);
        float f = (float)x;
        check("f32_i64", entry, F32_I64, bits32(f), threw, f >= -0x1p63f && f < 0x1p63f ? (int64_t)f : threw);
    }
    check("f64_loop", entry, F64_LOOP, 5, 6, 3000 * 3000 + 5 * 6);

    printf("%s: %u calls, %u failures\n", failures ? "FAILED" : "ok", calls, failures);
    fflush(stdout);
    return failures != 0;
}

#ifdef CSR_STANDALONE
int main(void) { return csr_self_check(); }
#endif
