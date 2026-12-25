// Stands in for the runtime's WASI 0.3 entry points and drives cjcj:wasip3/async directly.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define P3(name) __attribute__((import_module("cjcj:wasip3/async"), import_name(name)))
P3("waitable-set-new") int32_t set_new(void);
P3("waitable-set-wait") int32_t set_wait(int32_t set, uint32_t *payload);
P3("waitable-set-poll") int32_t set_poll(int32_t set, uint32_t *payload);
P3("waitable-set-drop") void set_drop(int32_t set);
P3("waitable-join") void join(int32_t waitable, int32_t set);
P3("subtask-drop") void subtask_drop(int32_t task);
P3("task-return-run") void return_run(int32_t failed);
P3("monotonic-now") uint64_t now(void);
P3("monotonic-wait-for") uint32_t wait_for(uint64_t nanoseconds);
P3("stream-u8-new") uint64_t stream_new(void);
P3("stream-u8-read") uint32_t stream_read(int32_t reader, uint8_t *data, int32_t count);
P3("stream-u8-write") uint32_t stream_write(int32_t writer, const uint8_t *data, int32_t count);
P3("stream-u8-drop-readable") void stream_drop_reader(int32_t reader);
P3("stream-u8-drop-writable") void stream_drop_writer(int32_t writer);
P3("future-u32-new") uint64_t future_new(void);
P3("future-u32-read") uint32_t future_read(int32_t reader, uint32_t *value);
P3("future-u32-write") uint32_t future_write(int32_t writer, const uint32_t *value);
P3("future-u32-drop-readable") void future_drop_reader(int32_t reader);
P3("future-u32-drop-writable") void future_drop_writer(int32_t writer);

enum { SUBTASK = 1, STREAM_READ = 2, FUTURE_READ = 4, RETURNED = 2 };
enum { EXIT = 0, WAIT = 2 };
#define BLOCKED 0xffffffffu
#define DELAY 20000000ull
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "async_probe.c:%d: " #condition "\n", __LINE__); __builtin_trap(); } } while (0)

extern void _start(void);
int32_t probe_link(void) { return 0; }

static uint64_t started;
static int32_t set, timer, reader, writer;
static uint8_t received[8];

static int32_t start_timer(void) {
    uint32_t status = wait_for(DELAY);
    CHECK((status & 15) != RETURNED);
    join((int32_t)(status >> 4), set);
    return (int32_t)(status >> 4);
}

__attribute__((export_name("cjw_wasip3_run"))) int32_t cjw_wasip3_run(void) {
    uint32_t payload[2];
    set = set_new();
    started = now();
    CHECK(set_poll(set, payload) == 0);
    // First wait inline, then let the host resume the task through the callback.
    timer = start_timer();
    CHECK(set_wait(set, payload) == SUBTASK);
    CHECK(payload[0] == (uint32_t)timer && payload[1] == RETURNED);
    subtask_drop(timer);
    CHECK(now() - started >= DELAY);

    uint64_t future = future_new();
    uint32_t sent = 0xc0de, value = 0;
    CHECK(future_read((int32_t)future, &value) == BLOCKED);
    CHECK(future_write((int32_t)(future >> 32), &sent) == 0);
    join((int32_t)future, set);
    CHECK(set_wait(set, payload) == FUTURE_READ && value == sent);
    join((int32_t)future, 0);
    future_drop_reader((int32_t)future);
    future_drop_writer((int32_t)(future >> 32));
    timer = start_timer();
    return WAIT | set << 4;
}

__attribute__((export_name("cjw_wasip3_callback"))) int32_t cjw_wasip3_callback(int32_t event, int32_t handle,
    int32_t result) {
    if (event == SUBTASK) {
        CHECK(handle == timer && result == RETURNED);
        subtask_drop(timer);
        uint64_t stream = stream_new();
        reader = (int32_t)stream;
        writer = (int32_t)(stream >> 32);
        CHECK(stream_read(reader, received, sizeof received) == BLOCKED);
        join(reader, set);
        CHECK(stream_write(writer, (const uint8_t *)"cjcj", 4) == 4u << 4);
        return WAIT | set << 4;
    }
    CHECK(event == STREAM_READ && handle == reader && result == 4 << 4);
    CHECK(memcmp(received, "cjcj", 4) == 0);
    join(reader, 0);
    stream_drop_reader(reader);
    stream_drop_writer(writer);
    set_drop(set);
    CHECK(now() - started >= 2 * DELAY);
    printf("wasip3 async clock, future and stream ok\n");
    fflush(stdout);
    return_run(0);
    // Cangjie's _start exits the process once main returns, so it has to come last.
    _start();
    return EXIT;
}
