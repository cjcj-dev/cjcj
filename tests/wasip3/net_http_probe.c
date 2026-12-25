// Live WASI 0.3 sockets + HTTP guest probe encoded directly by WasmP3Component.cj.
// Exercises:
//   1. wasi:sockets/types@0.3.0: TCP create, bind, listen, get-local-address, async connect, stream-tcp-read, drop
//   2. wasi:sockets/ip-name-lookup@0.3.0: async resolve-addresses("localhost")
//   3. wasi:http/{types,client}@0.3.0 via cjw_wasip3_http_table: fields.from-list, request.new, set-method/scheme/authority/path,
//      async client.send against 127.0.0.1:<HTTP_PORT>/ping, status==200, consume-body + stream-u8-read == "HTTP_P3_OK".
#include <stdbool.h>
#include <stdint.h>

#ifndef HTTP_PORT_STR
#define HTTP_PORT_STR "18080"
#endif

#define ASYNC_IMPORT(name) __attribute__((import_module("cjcj:wasip3/async"), import_name(name))) extern
#define SOCK_IMPORT(name) __attribute__((import_module("cjcj:wasip3/sockets"), import_name(name))) extern

ASYNC_IMPORT("waitable-set-new") uint32_t ws_new(void);
ASYNC_IMPORT("waitable-set-wait") uint32_t ws_wait(uint32_t ws, uint32_t *payload);
ASYNC_IMPORT("waitable-set-drop") void ws_drop(uint32_t ws);
ASYNC_IMPORT("waitable-join") void w_join(uint32_t w, uint32_t ws);
ASYNC_IMPORT("subtask-drop") void subtask_drop(uint32_t s);
ASYNC_IMPORT("task-return-run") void task_return_run(uint32_t failed);
ASYNC_IMPORT("stream-u8-read") uint32_t stream_u8_read(uint32_t rx, uint8_t *dst, uint32_t len);
ASYNC_IMPORT("stream-u8-drop-readable") void stream_u8_drop_r(uint32_t rx);

typedef struct {
    uint8_t v6;
    union {
        struct { uint16_t port; uint8_t ip[4]; } four;
        struct { uint16_t port; uint32_t flow; uint16_t ip[8]; uint32_t scope; } six;
    };
} WasiAddr;

typedef struct {
    uint8_t v6;
    union { uint8_t four[4]; uint16_t six[8]; };
} WasiIp;

typedef struct {
    uint8_t code;
    struct { uint8_t some; char *text; uint32_t len; } other;
} WasiError;

typedef struct {
    uint8_t failed;
    union { uint32_t handle; WasiAddr addr; WasiError error; };
} SockResult;

typedef struct {
    uint8_t failed;
    union { struct { WasiIp *items; uint32_t len; } list; WasiError error; };
} Resolved;

typedef struct { uint32_t self; WasiAddr peer; } ConnectArgs;

#define FLAT_ADDR uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t
SOCK_IMPORT("tcp-create") void tcp_create(uint32_t family, SockResult *out);
SOCK_IMPORT("tcp-bind") void tcp_bind(uint32_t self, FLAT_ADDR, SockResult *out);
SOCK_IMPORT("tcp-listen") void tcp_listen(uint32_t self, SockResult *out);
SOCK_IMPORT("tcp-get-local-address") void tcp_local(uint32_t self, SockResult *out);
SOCK_IMPORT("tcp-connect") uint32_t tcp_connect(const ConnectArgs *args, SockResult *out);
SOCK_IMPORT("tcp-drop") void tcp_drop(uint32_t self);
SOCK_IMPORT("resolve-addresses") uint32_t resolve_addresses(const char *name, uint32_t len, Resolved *out);
SOCK_IMPORT("stream-tcp-read") uint32_t stream_tcp_read(uint32_t rx, uint32_t *out, uint32_t count);
SOCK_IMPORT("stream-tcp-drop-readable") void stream_tcp_drop_r(uint32_t rx);

// Trampolines from http_trampolines.s (cjw_wasip3_http_table)
extern int32_t cjw_http_is_wired(void);
extern void cjw_http_fields_drop(uint32_t h);
extern void cjw_http_fields_from_list(uint32_t ptr, uint32_t len, uint32_t retptr);
extern void cjw_http_request_new(uint32_t headers, int32_t hasBody, uint32_t bodyRx, uint32_t trailersRx,
    int32_t hasOpts, uint32_t opts, uint32_t retptr);
extern int32_t cjw_http_request_set_method(uint32_t req, int32_t tag, uint32_t ptr, uint32_t len);
extern int32_t cjw_http_request_set_path_with_query(uint32_t req, int32_t isSome, uint32_t ptr, uint32_t len);
extern int32_t cjw_http_request_set_scheme(uint32_t req, int32_t isSome, int32_t tag, uint32_t ptr, uint32_t len);
extern int32_t cjw_http_request_set_authority(uint32_t req, int32_t isSome, uint32_t ptr, uint32_t len);
extern uint32_t cjw_http_response_get_status_code(uint32_t resp);
extern void cjw_http_response_consume_body(uint32_t resp, uint32_t ioRx, uint32_t retptr);
extern uint32_t cjw_http_client_send(uint32_t req, uint32_t retptr);
extern uint64_t cjw_http_trailers_future_new(void);
extern uint32_t cjw_http_trailers_future_write(uint32_t tx, uint32_t src);
extern void cjw_http_trailers_future_drop_writable(uint32_t tx);
extern void cjw_http_trailers_future_drop_readable(uint32_t rx);
extern uint64_t cjw_http_io_future_new(void);
extern uint32_t cjw_http_io_future_write(uint32_t tx, uint32_t src);
extern void cjw_http_io_future_drop_writable(uint32_t tx);
extern void cjw_http_io_future_drop_readable(uint32_t rx);

static uint8_t heap[65536];
static uint32_t heap_pos = 16;

__attribute__((export_name("cabi_realloc")))
uint32_t cabi_realloc(uint32_t old_ptr, uint32_t old_size, uint32_t align, uint32_t new_size) {
    (void)old_ptr;
    (void)old_size;
    if (new_size == 0) return align ? align : 1;
    if (align < 1) align = 1;
    uint32_t p = (heap_pos + align - 1u) & ~(align - 1u);
    if (p + new_size > sizeof(heap)) __builtin_trap();
    heap_pos = p + new_size;
    return (uint32_t)(uintptr_t)&heap[p];
}

static void check(bool cond) {
    if (!cond) __builtin_trap();
}

static void await_subtask(uint32_t status) {
    if ((status & 0xfu) == 2u) return;
    uint32_t sub = status >> 4;
    uint32_t ws = ws_new();
    w_join(sub, ws);
    uint32_t ev[2] = {0, 0};
    for (;;) {
        uint32_t kind = ws_wait(ws, ev);
        if (kind == 1u && ev[0] == sub && ev[1] == 2u) break;
    }
    w_join(sub, 0);
    subtask_drop(sub);
    ws_drop(ws);
}

static uint32_t await_waitable(uint32_t handle, uint32_t expected_kind) {
    uint32_t ws = ws_new();
    w_join(handle, ws);
    uint32_t ev[2] = {0, 0};
    for (;;) {
        uint32_t kind = ws_wait(ws, ev);
        if (kind == expected_kind && ev[0] == handle) break;
    }
    w_join(handle, 0);
    ws_drop(ws);
    return ev[1];
}

static void test_sockets(void) {
    SockResult res = {0};
    tcp_create(0, &res);
    check(!res.failed);
    uint32_t srv = res.handle;

    res = (SockResult){0};
    tcp_bind(srv, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, &res);
    check(!res.failed);

    res = (SockResult){0};
    tcp_listen(srv, &res);
    check(!res.failed);
    uint32_t incoming = res.handle;

    res = (SockResult){0};
    tcp_local(srv, &res);
    check(!res.failed && !res.addr.v6 && res.addr.four.port > 0);
    uint16_t port = res.addr.four.port;

    res = (SockResult){0};
    tcp_create(0, &res);
    check(!res.failed);
    uint32_t cli = res.handle;

    ConnectArgs cargs = {0};
    cargs.self = cli;
    cargs.peer.v6 = 0;
    cargs.peer.four.port = port;
    cargs.peer.four.ip[0] = 127;
    cargs.peer.four.ip[1] = 0;
    cargs.peer.four.ip[2] = 0;
    cargs.peer.four.ip[3] = 1;
    res = (SockResult){0};
    await_subtask(tcp_connect(&cargs, &res));
    check(!res.failed);

    uint32_t accepted = 0;
    uint32_t r = stream_tcp_read(incoming, &accepted, 1);
    if (r == 0xffffffffu) {
        r = await_waitable(incoming, 2u);
    }
    check((r >> 4) == 1u);

    tcp_drop(accepted);
    tcp_drop(cli);
    stream_tcp_drop_r(incoming);
    tcp_drop(srv);

    const char host[] = "localhost";
    Resolved dns = {0};
    await_subtask(resolve_addresses(host, 9u, &dns));
    check(!dns.failed && dns.list.len >= 1u);
}

static void test_http(void) {
    check(cjw_http_is_wired() == 1);

    // 1. fields.from-list([]) -> ok(fields)
    uint32_t fields_res[5] = {0};
    cjw_http_fields_from_list(0, 0, (uint32_t)(uintptr_t)fields_res);
    check((fields_res[0] & 0xffu) == 0u);
    uint32_t hdrs = fields_res[1];

    // 2. trailers future
    uint64_t tr_pair = cjw_http_trailers_future_new();
    uint32_t tr_rx = (uint32_t)tr_pair;
    uint32_t tr_tx = (uint32_t)(tr_pair >> 32);

    // 3. request.new(hdrs, none, tr_rx, none) -> (req, io_rx)
    uint32_t req_out[2] = {0, 0};
    cjw_http_request_new(hdrs, 0, 0, tr_rx, 0, 0, (uint32_t)(uintptr_t)req_out);
    uint32_t req = req_out[0];
    uint32_t req_io_rx = req_out[1];

    const char auth[] = "127.0.0.1:" HTTP_PORT_STR;
    const char path[] = "/ping";
    check(cjw_http_request_set_method(req, 0, 0, 0) == 0); // GET
    check(cjw_http_request_set_scheme(req, 1, 0, 0, 0) == 0); // HTTP
    check(cjw_http_request_set_authority(req, 1, (uint32_t)(uintptr_t)auth, (uint32_t)(sizeof(auth) - 1)) == 0);
    check(cjw_http_request_set_path_with_query(req, 1, (uint32_t)(uintptr_t)path, (uint32_t)(sizeof(path) - 1)) == 0);

    // 4. send(req) async + complete trailers future write
    uint64_t send_out[5] = {0};
    uint32_t send_status = cjw_http_client_send(req, (uint32_t)(uintptr_t)send_out);

    uint64_t ok_trailers[5] = {0};
    uint32_t tw = cjw_http_trailers_future_write(tr_tx, (uint32_t)(uintptr_t)ok_trailers);
    if (tw == 0xffffffffu) {
        (void)await_waitable(tr_tx, 5u);
    }
    cjw_http_trailers_future_drop_writable(tr_tx);

    await_subtask(send_status);
    check((((uint8_t *)send_out)[0]) == 0u);
    uint32_t resp = ((uint32_t *)send_out)[2];
    cjw_http_io_future_drop_readable(req_io_rx);

    check(cjw_http_response_get_status_code(resp) == 200u);

    uint64_t io_pair = cjw_http_io_future_new();
    uint32_t io_rx = (uint32_t)io_pair;
    uint32_t io_tx = (uint32_t)(io_pair >> 32);

    uint32_t consume_out[2] = {0, 0};
    cjw_http_response_consume_body(resp, io_rx, (uint32_t)(uintptr_t)consume_out);
    uint32_t body_rx = consume_out[0];
    uint32_t resp_tr_rx = consume_out[1];

    uint8_t body[32];
    uint32_t total = 0;
    for (;;) {
        uint32_t r = stream_u8_read(body_rx, body + total, (uint32_t)(sizeof(body) - total));
        if (r == 0xffffffffu) {
            r = await_waitable(body_rx, 2u);
        }
        total += (r >> 4);
        if ((r & 0xfu) != 0u) break;
    }
    stream_u8_drop_r(body_rx);
    cjw_http_trailers_future_drop_readable(resp_tr_rx);

    uint64_t ok_io[5] = {0};
    uint32_t iw = cjw_http_io_future_write(io_tx, (uint32_t)(uintptr_t)ok_io);
    if (iw == 0xffffffffu) {
        (void)await_waitable(io_tx, 5u);
    }
    cjw_http_io_future_drop_writable(io_tx);

    const char expected[] = "HTTP_P3_OK";
    check(total == 10u);
    for (uint32_t i = 0; i < 10u; i++) {
        check(body[i] == (uint8_t)expected[i]);
    }
}

__attribute__((export_name("cjw_wasip3_run")))
int32_t cjw_wasip3_run(void) {
    test_sockets();
    test_http();
    task_return_run(0);
    return 0; // EXIT
}

__attribute__((export_name("cjw_wasip3_callback")))
int32_t cjw_wasip3_callback(int32_t event, int32_t handle, int32_t result) {
    (void)event;
    (void)handle;
    (void)result;
    return 0;
}
