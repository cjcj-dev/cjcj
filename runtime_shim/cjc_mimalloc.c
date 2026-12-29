/* Compiler-only static mimalloc (v3.7.1) translation unit for cjc.
 *
 * Linked exclusively into packages/cjc (Linux x64/aarch64 and macOS arm64/x64),
 * never into the workspace link-option or user binaries.
 *
 * When CJCJ_DISABLE_MIMALLOC is defined (e.g. CJCJ_DISABLE_MIMALLOC=1), this
 * compiles to an empty stub so packages/cjc/cjpm.toml stays structurally
 * unchanged for same-commit glibc/system-allocator A/B comparisons.
 */

#if defined(CJCJ_DISABLE_MIMALLOC) || defined(_WIN32)

static const int cjc_mimalloc_disabled_stub __attribute__((unused)) = 0;

#else

/* Guard against upstream `#ifdef MI_OSX_INTERPOSE` when -DMI_OSX_INTERPOSE=0. */
#if defined(MI_OSX_INTERPOSE) && (MI_OSX_INTERPOSE == 0)
#undef MI_OSX_INTERPOSE
#endif

/* The Linux runtime can allocate while binding a new worker's TLS. Let
 * mimalloc reuse the thread heap if initialization has already entered it. */
#if defined(__linux__) && !defined(MI_TLS_RECURSE_GUARD)
#define MI_TLS_RECURSE_GUARD 1
#endif

/* Standalone compiler executable: skip redundant forced collection sweep in
 * atexit(_mi_auto_process_done) right before process exit (src/heap/process.c:825). */
#ifndef MI_SKIP_COLLECT_ON_EXIT
#define MI_SKIP_COLLECT_ON_EXIT 1
#endif

/* Default allow_thp=1 before any early allocation: preserves ZGC AnonTHP
 * (never triggers PR_SET_THP_DISABLE) while allowing fine-grained page purges. */
#ifndef MI_DEFAULT_ALLOW_THP
#define MI_DEFAULT_ALLOW_THP 1
#endif

#if defined(__GNUC__) && !defined(__clang__) && (__GNUC__ >= 7)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wstringop-overflow"
#endif
#include "third_party/mimalloc/src/static.c"
#if defined(__GNUC__) && !defined(__clang__) && (__GNUC__ >= 7)
#pragma GCC diagnostic pop
#endif

/* Configure compiler-oriented defaults while preserving MIMALLOC_* env var
 * overrides: mi_option_set_default only updates options not set by the env. */
__attribute__((constructor(101)))
static void cjc_mimalloc_configure_defaults(void)
{
    mi_option_set_default(mi_option_purge_delay, 50);
    mi_option_set_default(mi_option_purge_decommits, 1);
    mi_option_set_default(mi_option_allow_large_os_pages, 0);
    mi_option_set_default(mi_option_allow_thp, 1);
    mi_option_set_default(mi_option_arena_eager_commit, 2);
}

#if defined(__linux__) && defined(MI_MALLOC_OVERRIDE)
/* mimalloc v3.7.1 src/alloc/alloc-override.c does not define glibc's malloc_trim.
 * Export it explicitly so Utils.cj:707,724 (FreeIdleMemoryToOS) and
 * schmon.cpp:290 actively release idle pages back to the OS. */
__attribute__((visibility("default")))
int malloc_trim(size_t pad)
{
    (void)pad;
    mi_collect(true);
    return 1;
}
#endif

#endif /* !CJCJ_DISABLE_MIMALLOC && !_WIN32 */
