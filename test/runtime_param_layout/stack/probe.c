#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void note(const char *tag, uint64_t th, uint64_t co, uint32_t proc, uint64_t n) {
    const char *path = getenv("CJCJ337_OUT");
    FILE *f;
    if (path == NULL || path[0] == '\0') {
        return;
    }
    f = fopen(path, "a");
    if (f == NULL) {
        return;
    }
    fprintf(f, "%s th=%llu co=%llu proc=%u n=%llu\n", tag,
        (unsigned long long)th, (unsigned long long)co, proc, (unsigned long long)n);
    fclose(f);
}

// RuntimeConfigParamC on 64-bit hosts. See RuntimeParamABITest.NativeTrailingRecordsRemainAligned.
static uint64_t g_call_n;

int InitCJRuntime(void *param) {
    uint64_t th = 0;
    uint64_t co = 0;
    uint32_t proc = 0;
    if (param != NULL) {
        memcpy(&th, (char *)param + 144, 8);
        memcpy(&co, (char *)param + 152, 8);
        memcpy(&proc, (char *)param + 160, 4);
    }
    g_call_n++;
    note("callrt", th, co, proc, g_call_n);
    return 0;
}
