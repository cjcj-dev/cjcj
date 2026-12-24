/*
 * The native compiler configures macro coroutine stacks in
 * InvokeRuntime::CallRuntime (InvokeUtilCJNative.cpp:151-168).  A self-hosted
 * compiler must apply the same default before its process runtime starts.
 */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#if defined(_WIN32) && !defined(_WIN32_WINNT)
#define _WIN32_WINNT 0x0600 /* InitOnceExecuteOnce */
#endif
#ifndef _XOPEN_SOURCE
#define _XOPEN_SOURCE 700
#endif

#include <stdlib.h>
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <signal.h>
#include <windows.h>
#else
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>

/* This state belongs to a pthread, not a movable Cangjie coroutine. */
typedef struct {
    stack_t previous;
    void* memory;
    size_t size;
} CompilerSignalStack;

static pthread_key_t signalStackKey;
static pthread_once_t signalStackOnce = PTHREAD_ONCE_INIT;
static int signalStackKeyError;

static size_t MinSignalStackSize(void)
{
    const long macroMinimum = MINSIGSTKSZ;
    size_t minimum = macroMinimum > 0 ? (size_t)macroMinimum : 0;
#ifdef _SC_MINSIGSTKSZ
    const long kernelMinimum = sysconf(_SC_MINSIGSTKSZ);
    if (kernelMinimum > 0 && (size_t)kernelMinimum > minimum) {
        minimum = (size_t)kernelMinimum;
    }
#endif
    return minimum;
}

static void ReleaseCompilerSignalStack(void* value)
{
    CompilerSignalStack* owned = value;
    stack_t current;
    if (sigaltstack(NULL, &current) != 0) {
        /* An unverified registration must never be left pointing to freed memory. */
        fprintf(stderr, "cjc: cannot query signal stack at thread exit; retaining memory (errno=%d)\n", errno);
        return;
    }
    if (current.ss_sp == owned->memory && !(current.ss_flags & SS_DISABLE)) {
        stack_t restore = owned->previous;
        if (restore.ss_flags & SS_DISABLE) {
            /* Darwin validates the size of disabled stacks in its libc wrapper. */
            restore.ss_sp = NULL;
            restore.ss_flags = SS_DISABLE;
            const size_t minimum = MinSignalStackSize();
            if (restore.ss_size < minimum) {
                restore.ss_size = minimum;
            }
        }
        if (sigaltstack(&restore, NULL) != 0) {
            fprintf(stderr, "cjc: cannot restore signal stack at thread exit; retaining memory (errno=%d)\n", errno);
            return;
        }
    }
    /* A replacement installed by somebody else is left intact. */
    free(owned->memory);
    free(owned);
}

static void InitializeCompilerSignalStackKey(void)
{
    signalStackKeyError = pthread_key_create(&signalStackKey, ReleaseCompilerSignalStack);
}

/* One C2N call covers the whole decision: no CJ safepoint/migration between
 * querying this pthread's registration and installing its private buffer.
 * Returns an errno/pthread error number; it never calls back into Cangjie. */
int CJCJ_EnsureAltSignalStack(void)
{
    stack_t current;
    if (sigaltstack(NULL, &current) != 0) {
        return errno;
    }
    if (current.ss_flags & SS_ONSTACK) {
        return 0;
    }
    size_t minimum = MinSignalStackSize();
    if (minimum < 8192) {
        minimum = 8192;
    }
    if (!(current.ss_flags & SS_DISABLE) && current.ss_sp != NULL && current.ss_size >= minimum) {
        return 0;
    }
    int error = pthread_once(&signalStackOnce, InitializeCompilerSignalStackKey);
    if (error != 0 || signalStackKeyError != 0) {
        return error != 0 ? error : signalStackKeyError;
    }
    CompilerSignalStack* owned = pthread_getspecific(signalStackKey);
    if (owned == NULL) {
        owned = calloc(1, sizeof(*owned));
        if (owned == NULL) {
            return ENOMEM;
        }
        const long stackSize = SIGSTKSZ;
        owned->size = stackSize > 0 && (size_t)stackSize > minimum ? (size_t)stackSize : minimum;
        owned->memory = malloc(owned->size);
        if (owned->memory == NULL) {
            free(owned);
            return ENOMEM;
        }
        error = pthread_setspecific(signalStackKey, owned);
        if (error != 0) {
            free(owned->memory);
            free(owned);
            return error;
        }
    }
    owned->previous = current;
    stack_t replacement = {.ss_sp = owned->memory, .ss_flags = 0, .ss_size = owned->size};
    if (sigaltstack(&replacement, NULL) != 0) {
        /* Keep ownership in the pthread key even on failure, for retry/exit. */
        return errno;
    }
    return 0;
}
#endif

/* The stage-0 SDK may predate the runtime's phase-boundary release API. */
typedef size_t (*ReleaseFreeHeapFn)(size_t);
static ReleaseFreeHeapFn releaseFreeHeap;

#ifdef _WIN32
static INIT_ONCE releaseFreeHeapOnce = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK ResolveReleaseFreeHeap(PINIT_ONCE once, PVOID parameter, PVOID* context)
{
    (void)once;
    (void)parameter;
    (void)context;
    HMODULE runtime = GetModuleHandleA("libcangjie-runtime.dll");
    if (runtime != NULL) {
        FARPROC proc = GetProcAddress(runtime, "CJ_MCC_ReleaseFreeHeap");
        memcpy(&releaseFreeHeap, &proc, sizeof(releaseFreeHeap));
    }
    return TRUE;
}
#else
static pthread_once_t releaseFreeHeapOnce = PTHREAD_ONCE_INIT;

static void ResolveReleaseFreeHeap(void)
{
    releaseFreeHeap = (ReleaseFreeHeapFn)dlsym(RTLD_DEFAULT, "CJ_MCC_ReleaseFreeHeap");
}
#endif

size_t CJCJ_ReleaseFreeHeap(size_t keepBytes)
{
#ifdef _WIN32
    InitOnceExecuteOnce(&releaseFreeHeapOnce, ResolveReleaseFreeHeap, NULL, NULL);
#else
    pthread_once(&releaseFreeHeapOnce, ResolveReleaseFreeHeap);
#endif
    return releaseFreeHeap == NULL ? 0 : releaseFreeHeap(keepBytes);
}

#define UNIT_LEN 2
#define KB 1024
#define MB (KB * KB)
#define CO_STACK_SIZE (4 * KB)
#ifdef _WIN32
#define G_MIN_STACK_SIZE 128
#else
#define G_MIN_STACK_SIZE 64
#endif
#define G_MAX_STACK_SIZE (1UL * MB)

#ifndef CJCJ_COMMIT
#define CJCJ_COMMIT "unknown"
#endif

/* Default selfhost release version; build-compiler.mjs overrides it with
 * -DCJCJ_CANGJIE_VERSION so packages/basic sources stay version-independent. */
#ifndef CJCJ_CANGJIE_VERSION
#define CJCJ_CANGJIE_VERSION "1.2.0-alpha.20260721165458"
#endif

/* Read by cjcj::basic.CANGJIE_VERSION through a foreign func. */
const char* CjcjCangjieVersion(void)
{
    return CJCJ_CANGJIE_VERSION;
}

#ifdef _WIN32
#if defined(__GNUC__)
__declspec(dllexport) __attribute__((used))
#else
__declspec(dllexport)
#endif
const char g_cjcjProvenance[] = "CJCJ-COMMIT:" CJCJ_COMMIT;
#else
__attribute__((used, visibility("default")))
const char g_cjcjProvenance[] = "CJCJ-COMMIT:" CJCJ_COMMIT;
#endif

static size_t GetSizeFromEnv(const char* value)
{
    char* compact = malloc(strlen(value) + 1);
    size_t src = 0;
    size_t dst = 0;
    while (value[src] != '\0') {
        if (value[src] != ' ') {
            compact[dst++] = value[src];
        }
        ++src;
    }
    compact[dst] = '\0';
    if (dst <= UNIT_LEN) {
        free(compact);
        return SIZE_MAX;
    }

    char* unit = compact + dst - UNIT_LEN;
    unit[0] = (char)tolower((unsigned char)unit[0]);
    unit[1] = (char)tolower((unsigned char)unit[1]);
    if (strcmp(unit, "kb") != 0 && strcmp(unit, "mb") != 0 && strcmp(unit, "gb") != 0) {
        free(compact);
        return SIZE_MAX;
    }
    char unitKind = unit[0];
    *unit = '\0';

    char* end = NULL;
    long number = strtol(compact, &end, 10);
    if (end == compact || *end != '\0' || number < INT32_MIN || number > INT32_MAX) {
        free(compact);
        return SIZE_MAX;
    }
    if (number <= 0) {
        free(compact);
        return 0;
    }
    if (unitKind == 'm') {
        size_t size = (size_t)number * KB;
        free(compact);
        return size;
    }
    if (unitKind == 'g') {
        size_t size = (size_t)number * MB;
        free(compact);
        return size;
    }
    size_t size = (size_t)number;
    free(compact);
    return size;
}

static size_t GetStackSizeFromEnv(const char* name)
{
    const char* value = getenv(name);
    size_t stackSize = CO_STACK_SIZE;
    if (value != NULL) {
        stackSize = GetSizeFromEnv(value);
    }
#ifdef _WIN32
    else {
        /* The CRT environment may predate changes made through the Win32 API. */
        DWORD capacity = GetEnvironmentVariableA(name, NULL, 0);
        char* buffer = capacity == 0 ? NULL : malloc(capacity);
        if (buffer != NULL) {
            DWORD length = GetEnvironmentVariableA(name, buffer, capacity);
            if (length != 0 && length < capacity) {
                stackSize = GetSizeFromEnv(buffer);
            }
            free(buffer);
        }
    }
#endif
    if (stackSize < G_MIN_STACK_SIZE || stackSize > G_MAX_STACK_SIZE) {
        return CO_STACK_SIZE;
    }
    return stackSize;
}

#if defined(__linux__) || defined(_WIN32) || defined(__APPLE__)
/* Heap syntax follows the consumed runtime's CString::ParseSizeFromEnv,
 * not the independent coroutine-stack parser above. In particular, positive
 * digit strings are converted with base 0 (a leading zero means octal). */
#ifndef _WIN32
__attribute__((visibility("hidden")))
#endif
int CJCJ_CompilerHeapKilobytes(const char* hard, size_t* result)
{
    if (hard == NULL) return 0;
    char* compact = malloc(strlen(hard) + 1);
    if (compact == NULL) abort();
    size_t n = 0;
    for (size_t i = 0; hard[i] != '\0'; ++i) {
        if (hard[i] != ' ') compact[n++] = hard[i];
    }
    compact[n] = '\0';
    if (n <= 2) { free(compact); return 0; }
    const char unit = (char)tolower((unsigned char)compact[n - 2]);
    if (tolower((unsigned char)compact[n - 1]) != 'b' ||
        (unit != 'k' && unit != 'm' && unit != 'g')) {
        free(compact); return 0;
    }
    compact[n - 2] = '\0';
    size_t firstDigit = compact[0] == '+' ? 1 : 0;
    if (firstDigit == n - 2) { free(compact); return 0; }
    for (size_t i = firstDigit; i < n - 2; ++i) {
        if (compact[i] < '0' || compact[i] > '9') { free(compact); return 0; }
    }
    /* Preserve runtime base-0 conversion (including partial conversion), but
     * never turn zero or overflowing requests into valid compiler defaults.
     * Use 64-bit strtoull so LLP64 Windows does not truncate >32-bit counts.
     * Unrecognized requests must reach the original runtime unchanged. */
    const int savedErrno = errno;
    errno = 0;
    const unsigned long long parsed = strtoull(compact, NULL, 0);
    const int overflow = errno == ERANGE;
    errno = savedErrno;
    free(compact);
    if (overflow || parsed == 0) return 0;
#if ULLONG_MAX > SIZE_MAX
    if (parsed > SIZE_MAX) return 0;
#endif
    const size_t scale = unit == 'g' ? MB : unit == 'm' ? KB : 1;
    if ((size_t)parsed > SIZE_MAX / scale) return 0;
    const size_t kilobytes = (size_t)parsed * scale;
    if (kilobytes > SIZE_MAX / KB) return 0;
    *result = kilobytes;
    return 1;
}

#ifndef _WIN32
__attribute__((visibility("hidden")))
#endif
int CJCJ_CompilerHeapBelowMinimum(const char* hard)
{
    size_t size;
    return hard == NULL || (CJCJ_CompilerHeapKilobytes(hard, &size) && size < (size_t)4 * MB);
}
#endif

/* Async-signal-safe, zero-allocation crash message formatters shared with unit tests. */
size_t CJCJ_FormatWindowsExceptionMessage(uint32_t code, char* buf, size_t cap)
{
    static const char prefix[] = "Internal Compiler Error: Windows unexpected exception code (0x";
    static const char suffix[] = ") received.\n";
    static const char hex[] = "0123456789abcdef";
    const size_t prefixLen = sizeof(prefix) - 1;
    const size_t suffixLen = sizeof(suffix) - 1;
    const size_t needed = prefixLen + 8 + suffixLen;
    if (buf == NULL || cap <= needed) {
        return 0;
    }
    memcpy(buf, prefix, prefixLen);
    for (int shift = 28, idx = 0; shift >= 0; shift -= 4, ++idx) {
        buf[prefixLen + (size_t)idx] = hex[(code >> shift) & 0xFu];
    }
    memcpy(buf + prefixLen + 8, suffix, suffixLen);
    buf[needed] = '\0';
    return needed;
}

size_t CJCJ_FormatWindowsSignalMessage(int signum, char* buf, size_t cap)
{
    static const char prefix[] = "Internal Compiler Error: Windows signal (";
    static const char suffix[] = ") received.\n";
    const size_t prefixLen = sizeof(prefix) - 1;
    const size_t suffixLen = sizeof(suffix) - 1;
    char digits[16];
    size_t dlen = 0;
    unsigned int val = signum < 0 ? (unsigned int)(-(signum + 1)) + 1u : (unsigned int)signum;
    if (val == 0) {
        digits[dlen++] = '0';
    } else {
        while (val > 0 && dlen < sizeof(digits)) {
            digits[dlen++] = (char)('0' + (val % 10u));
            val /= 10u;
        }
    }
    const size_t signLen = signum < 0 ? 1u : 0u;
    const size_t needed = prefixLen + signLen + dlen + suffixLen;
    if (buf == NULL || cap <= needed) {
        return 0;
    }
    size_t pos = 0;
    memcpy(buf + pos, prefix, prefixLen);
    pos += prefixLen;
    if (signum < 0) {
        buf[pos++] = '-';
    }
    for (size_t i = dlen; i > 0; --i) {
        buf[pos++] = digits[i - 1];
    }
    memcpy(buf + pos, suffix, suffixLen);
    pos += suffixLen;
    buf[pos] = '\0';
    return pos;
}

#ifdef _WIN32
static void WriteWindowsStderrRaw(const char* msg, size_t len)
{
    if (msg == NULL || len == 0) {
        return;
    }
    HANDLE hErr = GetStdHandle(STD_ERROR_HANDLE);
    if (hErr != NULL && hErr != INVALID_HANDLE_VALUE) {
        DWORD written = 0;
        (void)WriteFile(hErr, msg, (DWORD)len, &written, NULL);
    }
}

static void SuppressWindowsErrorDialogs(void)
{
    UINT prev = SetErrorMode(0);
    (void)SetErrorMode(prev | SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
}

/* Crash diagnostics begin. No heap, stdio or managed code. The buffers are static
 * because a stack overflow leaves the filter almost no stack; crashDetailsEntered
 * gives them a single owner and stops a fault in here from recursing. Each line is
 * written as soon as it is complete, so a later fault keeps the earlier ones. */
#define CRASH_MAX_FRAMES 16
static volatile LONG crashDetailsEntered;
static char crashLine[MAX_PATH + 128];
static size_t crashLineLength;
static char crashModulePath[MAX_PATH];
static void* crashFrames[CRASH_MAX_FRAMES];

static void CrashText(const char* text)
{
    /* Reserve the last byte for the newline. */
    while (*text != '\0' && crashLineLength < sizeof(crashLine) - 1) {
        crashLine[crashLineLength++] = *text++;
    }
}

static void CrashHex(uint64_t value)
{
    char digits[17];
    size_t pos = sizeof(digits) - 1;
    digits[pos] = '\0';
    do {
        digits[--pos] = "0123456789abcdef"[value & 0xFu];
        value >>= 4;
    } while (value != 0);
    CrashText("0x");
    CrashText(digits + pos);
}

static void CrashDecimal(uint32_t value)
{
    char digits[11];
    size_t pos = sizeof(digits) - 1;
    digits[pos] = '\0';
    do {
        digits[--pos] = (char)('0' + value % 10u);
        value /= 10u;
    } while (value != 0);
    CrashText(digits + pos);
}

static void CrashField(const char* label, uint64_t value)
{
    CrashText(label);
    CrashHex(value);
}

static void CrashEndLine(void)
{
    crashLine[crashLineLength++] = '\n';
    WriteWindowsStderrRaw(crashLine, crashLineLength);
    crashLineLength = 0;
}

/* Append module+0xRVA, or the raw address when no loaded module owns it. */
static void CrashAddress(const void* address, int fullPath)
{
    HMODULE module = NULL;
    if (address == NULL ||
        !GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            (LPCSTR)address, &module) || module == NULL) {
        CrashHex((uint64_t)(uintptr_t)address);
        return;
    }
    const DWORD length = GetModuleFileNameA(module, crashModulePath, (DWORD)sizeof(crashModulePath));
    crashModulePath[sizeof(crashModulePath) - 1] = '\0';
    const char* name = length == 0 ? "<unknown module>" : crashModulePath;
    if (!fullPath) {
        for (const char* p = name; *p != '\0'; ++p) {
            if (*p == '\\' || *p == '/') {
                name = p + 1;
            }
        }
    }
    CrashText(name);
    CrashField("+", (uint64_t)((uintptr_t)address - (uintptr_t)module));
}

static void WriteWindowsCrashDetails(const EXCEPTION_POINTERS* ep)
{
    if (InterlockedExchange(&crashDetailsEntered, 1) != 0) {
        return;
    }
    const EXCEPTION_RECORD* record = ep != NULL ? ep->ExceptionRecord : NULL;
    if (record != NULL) {
        CrashField("  ExceptionCode: ", record->ExceptionCode);
        CrashField(" ExceptionAddress: ", (uint64_t)(uintptr_t)record->ExceptionAddress);
        CrashText(" NumberParameters: ");
        CrashDecimal(record->NumberParameters);
        CrashEndLine();
        if (record->NumberParameters >= 2) {
            const ULONG_PTR kind = record->ExceptionInformation[0];
            CrashField("  ExceptionInformation[0]: ", kind);
            /* Only these two codes define the parameters as access kind and address. */
            const int isAccess = record->ExceptionCode == EXCEPTION_ACCESS_VIOLATION ||
                record->ExceptionCode == EXCEPTION_IN_PAGE_ERROR;
            if (isAccess) {
                CrashText(kind == 0 ? " (read)" : kind == 1 ? " (write)" : kind == 8 ? " (DEP)" : " (unknown)");
            }
            CrashField(" ExceptionInformation[1]: ", record->ExceptionInformation[1]);
            if (isAccess) {
                CrashText(" (faulting address)");
            }
            CrashEndLine();
        }
        CrashText("  Faulting module: ");
        CrashAddress(record->ExceptionAddress, 1);
        CrashEndLine();
    }
#if defined(_M_X64) || defined(__x86_64__)
    const CONTEXT* context = ep != NULL ? ep->ContextRecord : NULL;
    if (context != NULL) {
        CrashField("  Rip: ", context->Rip);
        CrashField(" Rsp: ", context->Rsp);
        CrashField(" Rbp: ", context->Rbp);
        CrashField(" R15: ", context->R15);
        CrashEndLine();
    }
#endif
    /* Rsp outside these bounds means the fault happened on a coroutine stack. */
    const NT_TIB* tib = (const NT_TIB*)NtCurrentTeb();
    CrashField("  TEB StackBase: ", (uint64_t)(uintptr_t)tib->StackBase);
    CrashField(" StackLimit: ", (uint64_t)(uintptr_t)tib->StackLimit);
    CrashEndLine();

    const uint32_t count = RtlCaptureStackBackTrace(0, CRASH_MAX_FRAMES, crashFrames, NULL);
    CrashText("  Stack frames: ");
    CrashDecimal(count);
    CrashEndLine();
    for (uint32_t i = 0; i < count; ++i) {
        CrashText("    #");
        CrashDecimal(i);
        CrashText(" ");
        CrashAddress(crashFrames[i], 0);
        CrashEndLine();
    }
}
/* Crash diagnostics end. */

/* Pure-C SEH filter: never allocates, never calls managed code, never returns
 * a negative raw NTSTATUS (which Windows can treat as EXCEPTION_CONTINUE_EXECUTION). */
static LONG WINAPI CjcjWindowsUnhandledExceptionFilter(EXCEPTION_POINTERS* ep)
{
    DWORD code = (ep != NULL && ep->ExceptionRecord != NULL) ? ep->ExceptionRecord->ExceptionCode : 0u;
    char buf[128];
    size_t len = CJCJ_FormatWindowsExceptionMessage((uint32_t)code, buf, sizeof(buf));
    WriteWindowsStderrRaw(buf, len);
    WriteWindowsCrashDetails(ep);
    return EXCEPTION_EXECUTE_HANDLER;
}

static void __cdecl CjcjWindowsSignalHandler(int signum)
{
    char buf[128];
    size_t len = CJCJ_FormatWindowsSignalMessage(signum, buf, sizeof(buf));
    WriteWindowsStderrRaw(buf, len);
    _exit(128 + (signum & 0x7f));
}

void CJCJ_RegisterWindowsExceptionHandler(void)
{
    SuppressWindowsErrorDialogs();
    (void)SetUnhandledExceptionFilter(CjcjWindowsUnhandledExceptionFilter);
}

void CJCJ_RegisterWindowsSignalHandler(void)
{
    SuppressWindowsErrorDialogs();
    (void)signal(SIGABRT, CjcjWindowsSignalHandler);
    (void)signal(SIGFPE, CjcjWindowsSignalHandler);
    (void)signal(SIGILL, CjcjWindowsSignalHandler);
    (void)signal(SIGSEGV, CjcjWindowsSignalHandler);
}
#endif

#if defined(_MSC_VER)
static void __cdecl CallRuntime(void);
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) void(__cdecl* CallRuntimeInitializer)(void) = CallRuntime;

static void __cdecl CallRuntime(void)
#else
__attribute__((constructor)) static void CallRuntime(void)
#endif
{
    char stackSize[32];
    (void)snprintf(stackSize, sizeof(stackSize), "%zukb", GetStackSizeFromEnv("cjStackSize"));
#ifdef _WIN32
    (void)_putenv_s("cjStackSize", stackSize);
    /* Stage 1 and the SDK runtime can use different CRT environment snapshots. */
    HMODULE msvcrt = GetModuleHandleA("msvcrt.dll");
    if (msvcrt != NULL) {
        typedef int (__cdecl *PutEnvFn)(const char*);
        PutEnvFn putEnv = NULL;
        FARPROC proc = GetProcAddress(msvcrt, "_putenv");
        memcpy(&putEnv, &proc, sizeof(putEnv));
        if (putEnv != NULL) {
            char entry[sizeof("cjStackSize=") + sizeof(stackSize)];
            (void)snprintf(entry, sizeof(entry), "cjStackSize=%s", stackSize);
            (void)putEnv(entry);
        }
    }
    HMODULE ucrt = GetModuleHandleA("ucrtbase.dll");
    if (ucrt != NULL) {
        typedef errno_t (__cdecl *PutEnvSecureFn)(const char*, const char*);
        PutEnvSecureFn putEnvSecure = NULL;
        FARPROC proc = GetProcAddress(ucrt, "_putenv_s");
        memcpy(&putEnvSecure, &proc, sizeof(putEnvSecure));
        if (putEnvSecure != NULL) {
            (void)putEnvSecure("cjStackSize", stackSize);
        }
    }
#else
    (void)setenv("cjStackSize", stackSize, 1);
#endif
}
