/* Windows (llvm-mingw-msvcrt) boundary-safe mimalloc (v3.7.1) shim for cjc.exe.
 *
 * Linked conditionally by build/build-compiler.mjs (buildWindowsCompilerOverrideLinkOption)
 * only when libmimalloc.dll.a is present in the native LLVM artifact and
 * CJCJ_DISABLE_MIMALLOC != 1.
 *
 * Uses GNU/lld --wrap={malloc,calloc,realloc,free,_heapmin} together with
 * O(1) mi_is_in_heap_region(p) ownership routing so pointers originating from
 * foreign DLLs (libc++.dll / msvcrt.dll) are always returned to msvcrt.dll.
 */

#if defined(_WIN32) && !defined(CJCJ_DISABLE_MIMALLOC)

#include <stddef.h>
#include "mimalloc.h"

extern void* __real_malloc(size_t size);
extern void* __real_calloc(size_t nmemb, size_t size);
extern void* __real_realloc(void* p, size_t newsize);
extern void  __real_free(void* p);
extern int   __real__heapmin(void);

__attribute__((constructor(101)))
static void cjc_mimalloc_win_configure_defaults(void)
{
    mi_option_set_default(mi_option_purge_delay, 50);
    mi_option_set_default(mi_option_purge_decommits, 1);
    mi_option_set_default(mi_option_allow_large_os_pages, 0);
    mi_option_set_default(mi_option_allow_thp, 1);
    mi_option_set_default(mi_option_arena_eager_commit, 2);
}

void* __wrap_malloc(size_t size)
{
    return mi_malloc(size);
}

void* __wrap_calloc(size_t nmemb, size_t size)
{
    return mi_calloc(nmemb, size);
}

void* __wrap_realloc(void* p, size_t newsize)
{
    if (p == NULL) {
        return mi_malloc(newsize);
    }
    if (mi_is_in_heap_region(p)) {
        return mi_realloc(p, newsize);
    }
    return __real_realloc(p, newsize);
}

void __wrap_free(void* p)
{
    if (p == NULL) {
        return;
    }
    if (mi_is_in_heap_region(p)) {
        mi_free(p);
    } else {
        __real_free(p);
    }
}

int __wrap__heapmin(void)
{
    mi_collect(true);
    return __real__heapmin();
}

#else

static const int cjc_mimalloc_win_shim_stub __attribute__((unused)) = 0;

#endif /* _WIN32 && !CJCJ_DISABLE_MIMALLOC */
