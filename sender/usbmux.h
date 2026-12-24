/*
 * usbmux.h — usbmuxd protocol client (macOS/Linux/Windows)
 *
 * Talks to the system usbmuxd daemon to discover iOS devices
 * and open TCP tunnels over USB.
 *
 * macOS/Linux: Unix socket /var/run/usbmuxd
 * Windows:     TCP localhost:27015
 */

#ifndef USBMUX_H
#define USBMUX_H

#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#include <winsock2.h>
typedef SOCKET mux_socket_t;
#define MUX_INVALID_SOCKET INVALID_SOCKET
#else
typedef int mux_socket_t;
#define MUX_INVALID_SOCKET (-1)
#endif

/* Connect to the usbmuxd daemon. Returns socket or MUX_INVALID_SOCKET. */
mux_socket_t mux_connect_daemon(void);

/* Wait until at least one iOS device is connected over USB. Stores the IDs of all
 * of them (at most max_ids) and returns how many there are, or -1. */
int mux_wait_for_devices(mux_socket_t sock, int *ids, int max_ids);

/* Open a TCP tunnel to `port` on device `device_id`, over a new connection to
 * usbmuxd. Returns a socket connected to the device, or MUX_INVALID_SOCKET if
 * nothing on the device is listening on that port. */
mux_socket_t mux_connect_device(int device_id, uint16_t port);

/* Send all of `buf`. Returns 0 on success, -1 if the connection is gone. */
int mux_send_all(mux_socket_t sock, const void *buf, size_t len);

/* Close a mux socket. */
void mux_close(mux_socket_t sock);

#endif /* USBMUX_H */
