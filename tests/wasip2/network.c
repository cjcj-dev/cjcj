// Exercise the generated resource ABI and make an actual outgoing request to the test server.
#include <cjcj_network.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>

__attribute__((export_name("ping"))) uint32_t ping(void) { return 42; }

// Exercise the same wasi-libc descriptor path that a std.net shim can use.
static int32_t check_tcp(void)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 7;
    struct sockaddr_in addr = {
        .sin_family = AF_INET, .sin_port = htons(TCP_PORT), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    char reply;
    bool ok = connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0 &&
        send(fd, "a", 1, 0) == 1 && recv(fd, &reply, 1, 0) == 1 && reply == 'b';
    close(fd);
    return ok ? 0 : 8;
}

int32_t check_network(void)
{
    wasi_sockets_tcp_own_tcp_socket_t socket;
    wasi_sockets_network_error_code_t socket_error;
    if (!wasi_sockets_tcp_create_socket_create_tcp_socket(
            WASI_SOCKETS_NETWORK_IP_ADDRESS_FAMILY_IPV4, &socket, &socket_error)) return 1;
    wasi_sockets_tcp_tcp_socket_drop_own(socket);

    wasi_http_types_own_outgoing_request_t request =
        wasi_http_types_constructor_outgoing_request(wasi_http_types_constructor_fields());
    wasi_http_types_borrow_outgoing_request_t req = wasi_http_types_borrow_outgoing_request(request);
    wasi_http_types_scheme_t scheme = {.tag = WASI_HTTP_TYPES_SCHEME_HTTP};
    cjcj_network_string_t authority, path;
    cjcj_network_string_set(&authority, AUTHORITY);
    cjcj_network_string_set(&path, "/wasip2");
    if (!wasi_http_types_method_outgoing_request_set_scheme(req, &scheme) ||
        !wasi_http_types_method_outgoing_request_set_authority(req, &authority) ||
        !wasi_http_types_method_outgoing_request_set_path_with_query(req, &path)) {
        wasi_http_types_outgoing_request_drop_own(request);
        return 2;
    }

    wasi_http_types_own_future_incoming_response_t future;
    wasi_http_types_error_code_t error;
    if (!wasi_http_outgoing_handler_handle(request, NULL, &future, &error)) {
        wasi_http_types_error_code_free(&error);
        return 3;
    }
    wasi_http_types_borrow_future_incoming_response_t pending = wasi_http_types_borrow_future_incoming_response(future);
    wasi_io_poll_own_pollable_t ready = wasi_http_types_method_future_incoming_response_subscribe(pending);
    wasi_io_poll_method_pollable_block(wasi_io_poll_borrow_pollable(ready));
    wasi_io_poll_pollable_drop_own(ready);
    wasi_http_types_result_result_own_incoming_response_error_code_void_t result;
    bool done = wasi_http_types_method_future_incoming_response_get(pending, &result);
    wasi_http_types_future_incoming_response_drop_own(future);
    if (!done || result.is_err) return 4;
    if (result.val.ok.is_err) {
        wasi_http_types_error_code_free(&result.val.ok.val.err);
        return 5;
    }
    wasi_http_types_own_incoming_response_t response = result.val.ok.val.ok;
    int status = wasi_http_types_method_incoming_response_status(wasi_http_types_borrow_incoming_response(response));
    wasi_http_types_incoming_response_drop_own(response);
    return status == 204 ? check_tcp() : 6;
}
