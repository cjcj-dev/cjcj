#if defined(__linux__) && !defined(_XOPEN_SOURCE)
#define _XOPEN_SOURCE 700
#endif
#include <stdlib.h>

// Preserve the frontend's long-double parse followed by float rounding.
double CJSelfhostStrtoldToFloat32(const char *value)
{
    return (float)strtold(value, NULL);
}

#ifdef __linux__
#include "macro_runtime_binding.inc"
#endif
