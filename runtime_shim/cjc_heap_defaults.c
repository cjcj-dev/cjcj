/* Compiler-only startup adapter. Linked by packages/cjc, never by utils or user
 * programs. Target init uses ConfigV1; stage1 uses the host init ABI.
 * Linux and Windows use GNU/lld --wrap so only calls in this executable are
 * redirected. Darwin defines private-external overrides in the executable and
 * forwards to libcangjie-runtime.dylib through dlsym(RTLD_NEXT, ...). */
#if defined(__linux__) || defined(_WIN32) || defined(__APPLE__)
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#if defined(_WIN32) && !defined(WIN32_LEAN_AND_MEAN)
#define WIN32_LEAN_AND_MEAN
#endif

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <windows.h>
#elif defined(__APPLE__)
#include <dlfcn.h>
#endif

typedef struct {
    const char* name;
    const char* value;
} RuntimeConfigEntryV1;

typedef void (*RuntimeInitFn)(void);
typedef void (*RuntimeInitV1Fn)(const RuntimeConfigEntryV1*, size_t);

/* Compiler policy only; the runtime default and child environment stay intact. */
#define CJC_DEFAULT_HARD "4GB"
/* A compiler process is short-lived. Heap memory that ZGC gives back during a
 * run is soon committed and cleared again, and that costs more CPU than the
 * uncommit saves. Keep the heap committed; process exit releases it. */
#define CJC_DEFAULT_UNCOMMIT "0"

extern int CJCJ_CompilerHeapBelowMinimum(const char* hard);

/* Runtime heap arguments are consumed synchronously during init. Restore the
 * environment before any compiler work/child process starts; applications do
 * not inherit a compiler-injected minimum. Invalid requests retain runtime
 * validation, rather than silently turning a spelling error into 4 GiB. */
static char* CopyCString(const char* value)
{
    if (value == NULL) return NULL;
    size_t len = strlen(value) + 1;
    char* copy = malloc(len);
    if (copy == NULL) abort();
    memcpy(copy, value, len);
    return copy;
}

#if defined(_WIN32)
static char* ReadEnvCopy(const char* name)
{
    const char* value = getenv(name);
    if (value != NULL) {
        return CopyCString(value);
    }
    /* The CRT environment may predate changes made through the Win32 API. */
    DWORD capacity = GetEnvironmentVariableA(name, NULL, 0);
    if (capacity == 0) return NULL;
    char* buffer = malloc((size_t)capacity);
    if (buffer == NULL) abort();
    DWORD length = GetEnvironmentVariableA(name, buffer, capacity);
    if (length >= capacity) {
        free(buffer);
        return NULL;
    }
    buffer[length] = '\0';
    return buffer;
}

#if !defined(CJCJ_LEGACY_HOST_RUNTIME)
static int HasEnv(const char* name)
{
    if (getenv(name) != NULL) return 1;
    return GetEnvironmentVariableA(name, NULL, 0) != 0;
}
#endif

static void WriteWindowsEnvAllCrts(const char* name, const char* value)
{
    const char* effective = value != NULL ? value : "";
    if (_putenv_s(name, effective) != 0) abort();
    /* Stage 1 and the SDK runtime can use different CRT environment snapshots. */
    HMODULE msvcrt = GetModuleHandleA("msvcrt.dll");
    if (msvcrt != NULL) {
        typedef int (__cdecl *PutEnvFn)(const char*);
        PutEnvFn putEnv = NULL;
        FARPROC proc = GetProcAddress(msvcrt, "_putenv");
        memcpy(&putEnv, &proc, sizeof(putEnv));
        if (putEnv != NULL) {
            size_t nameLen = strlen(name);
            size_t valLen = strlen(effective);
            char* entry = malloc(nameLen + 1 + valLen + 1);
            if (entry == NULL) abort();
            memcpy(entry, name, nameLen);
            entry[nameLen] = '=';
            memcpy(entry + nameLen + 1, effective, valLen + 1);
            int rc = putEnv(entry);
            free(entry);
            if (rc != 0) abort();
        }
    }
    HMODULE ucrt = GetModuleHandleA("ucrtbase.dll");
    if (ucrt != NULL) {
        typedef errno_t (__cdecl *PutEnvSecureFn)(const char*, const char*);
        PutEnvSecureFn putEnvSecure = NULL;
        FARPROC proc = GetProcAddress(ucrt, "_putenv_s");
        memcpy(&putEnvSecure, &proc, sizeof(putEnvSecure));
        if (putEnvSecure != NULL) {
            if (putEnvSecure(name, effective) != 0) abort();
        }
    }
}

static char* RaiseEnvironment(const char* previous)
{
    char* saved = CopyCString(previous);
    WriteWindowsEnvAllCrts("cjHeapSize", CJC_DEFAULT_HARD);
    return saved;
}

static void RestoreEnvironment(char* saved)
{
    WriteWindowsEnvAllCrts("cjHeapSize", saved);
    free(saved);
}
#else
static char* ReadEnvCopy(const char* name)
{
    return CopyCString(getenv(name));
}

#if defined(__APPLE__) || !defined(CJCJ_LEGACY_HOST_RUNTIME)
static int HasEnv(const char* name)
{
    return getenv(name) != NULL;
}
#endif

static char* RaiseEnvironment(const char* previous)
{
    char* saved = CopyCString(previous);
    if (setenv("cjHeapSize", CJC_DEFAULT_HARD, 1) != 0) abort();
    return saved;
}

static void RestoreEnvironment(char* saved)
{
    int rc = saved ? setenv("cjHeapSize", saved, 1) : unsetenv("cjHeapSize");
    free(saved);
    if (rc != 0) abort();
}
#endif

#if defined(__APPLE__) || defined(CJCJ_LEGACY_HOST_RUNTIME)
static void ApplyCompilerHeapDefaultsLegacy(RuntimeInitFn realInit)
{
    char* envHard = ReadEnvCopy("cjHeapSize");
    int raise = CJCJ_CompilerHeapBelowMinimum(envHard);
    char* saved = raise ? RaiseEnvironment(envHard) : NULL;
    free(envHard);
    realInit();
    if (raise) RestoreEnvironment(saved);
}
#endif

#if defined(__APPLE__) || !defined(CJCJ_LEGACY_HOST_RUNTIME)
static void ApplyCompilerHeapDefaultsV1(
    RuntimeInitV1Fn realInitV1,
    const RuntimeConfigEntryV1* entries,
    size_t count)
{
    if (entries == NULL && count != 0) {
        realInitV1(entries, count);
        return;
    }

    char* envHard = ReadEnvCopy("cjHeapSize");

    const char* tableHard = NULL;
    int uncommitChosen = HasEnv("cjUncommit") || HasEnv("cjUncommitDelay");
    int tableMalformed = 0;

    for (size_t i = 0; i < count; ++i) {
        if (entries[i].name == NULL || entries[i].value == NULL) {
            tableMalformed = 1;
            break;
        }
        if (strcmp(entries[i].name, "cjHeapSize") == 0)
            tableHard = entries[i].value;
        else if (strcmp(entries[i].name, "cjUncommit") == 0 || strcmp(entries[i].name, "cjUncommitDelay") == 0)
            uncommitChosen = 1;
    }

    /* Leave malformed tables to the runtime validator. */
    if (tableMalformed) {
        free(envHard);
        realInitV1(entries, count);
        return;
    }

    /* env hard > explicit table hard > compiler default.
     * Never fabricate cjSoftMaxHeapSize: explicit user/table soft limits pass
     * through untouched, while an unset soft limit keeps ZGC Automatic Heap
     * Sizing enabled (zArguments.cpp:22-41, zHeuristics.cpp:68-72,113-117). */
    const char* hard = envHard ? envHard : tableHard;
    int minimum = CJCJ_CompilerHeapBelowMinimum(hard);
    /* Any explicit uncommit setting, from either source, wins. Uncommit does not
     * depend on the heap size, so an explicit cjHeapSize still gets this default. */
    int needUncommit = !uncommitChosen;
    if (!minimum && !needUncommit) {
        free(envHard);
        realInitV1(entries, count);
        return;
    }

    int needHard = minimum && tableHard == NULL;
    int raiseEnv = minimum && envHard != NULL;

    size_t extra = (needHard ? 1 : 0) + (needUncommit ? 1 : 0);
    if (count > SIZE_MAX / sizeof(RuntimeConfigEntryV1) - extra) {
        abort();
    }

    RuntimeConfigEntryV1* defaults = malloc((count + extra) * sizeof(*defaults));
    if (defaults == NULL) abort();
    for (size_t i = 0; i < count; ++i) {
        defaults[i] = entries[i];
        if (minimum && strcmp(defaults[i].name, "cjHeapSize") == 0)
            defaults[i].value = CJC_DEFAULT_HARD;
    }
    size_t n = count;
    if (needHard)
        defaults[n++] = (RuntimeConfigEntryV1){"cjHeapSize", CJC_DEFAULT_HARD};
    if (needUncommit)
        defaults[n++] = (RuntimeConfigEntryV1){"cjUncommit", CJC_DEFAULT_UNCOMMIT};

    /* The runtime retains this table until process exit. */
    char* saved = raiseEnv ? RaiseEnvironment(envHard) : NULL;
    free(envHard);
    realInitV1(defaults, n);
    if (raiseEnv) RestoreEnvironment(saved);
}
#endif

#if defined(__APPLE__)
static RuntimeInitV1Fn ResolveDarwinInitV1(void)
{
    void* sym = dlsym(RTLD_NEXT, "CJ_MRT_CjRuntimeInitWithConfigV1");
    RuntimeInitV1Fn fn = NULL;
    memcpy(&fn, &sym, sizeof(fn));
    return fn;
}

static RuntimeInitFn ResolveDarwinInit(void)
{
    void* sym = dlsym(RTLD_NEXT, "CJ_MRT_CjRuntimeInit");
    RuntimeInitFn fn = NULL;
    memcpy(&fn, &sym, sizeof(fn));
    return fn;
}

__attribute__((visibility("hidden")))
void CJ_MRT_CjRuntimeInitWithConfigV1(const RuntimeConfigEntryV1* entries, size_t count)
{
    RuntimeInitV1Fn realInitV1 = ResolveDarwinInitV1();
    if (realInitV1 == NULL) abort();
    ApplyCompilerHeapDefaultsV1(realInitV1, entries, count);
}

__attribute__((visibility("hidden")))
void CJ_MRT_CjRuntimeInit(void)
{
    RuntimeInitV1Fn realInitV1 = ResolveDarwinInitV1();
    if (realInitV1 != NULL) {
        ApplyCompilerHeapDefaultsV1(realInitV1, NULL, 0);
        return;
    }
    RuntimeInitFn realInit = ResolveDarwinInit();
    if (realInit == NULL) abort();
    ApplyCompilerHeapDefaultsLegacy(realInit);
}
#else /* __linux__ || _WIN32 (GNU / lld --wrap) */
#ifdef CJCJ_LEGACY_HOST_RUNTIME
extern void __real_CJ_MRT_CjRuntimeInit(void);
void __wrap_CJ_MRT_CjRuntimeInit(void)
{
    ApplyCompilerHeapDefaultsLegacy(__real_CJ_MRT_CjRuntimeInit);
}
#else
extern void CJ_MRT_CjRuntimeInitWithConfigV1(const RuntimeConfigEntryV1*, size_t);
extern void __real_CJ_MRT_CjRuntimeInitWithConfigV1(const RuntimeConfigEntryV1*, size_t);

void __wrap_CJ_MRT_CjRuntimeInitWithConfigV1(const RuntimeConfigEntryV1* entries, size_t count)
{
    ApplyCompilerHeapDefaultsV1(__real_CJ_MRT_CjRuntimeInitWithConfigV1, entries, count);
}

void __wrap_CJ_MRT_CjRuntimeInit(void)
{
    /* Call the unwrapped symbol name so COFF/MinGW lld --wrap fetches
     * CJ_MRT_CjRuntimeInitWithConfigV1 from libcangjie-runtime.dll even when
     * main() only references CJ_MRT_CjRuntimeInit, and rewrites this call to
     * __wrap_CJ_MRT_CjRuntimeInitWithConfigV1. */
    CJ_MRT_CjRuntimeInitWithConfigV1(NULL, 0);
}
#endif /* legacy / ConfigV1 */
#endif /* __APPLE__ / --wrap */
#endif /* __linux__ || _WIN32 || __APPLE__ */
