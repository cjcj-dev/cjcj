#include <stdint.h>

__attribute__((export_name("ping"))) uint32_t ping(void) { return 42; }
__attribute__((export_name("async-add"))) uint32_t async_add(uint32_t a, uint32_t b) { return a + b; }
int32_t probe_link(void) { return 0; }
