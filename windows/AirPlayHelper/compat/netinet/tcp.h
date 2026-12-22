// Windows keepalive options used by the shared HTTP session adapter.
#include <mstcpip.h>
#ifndef TCP_KEEPALIVE
#define TCP_KEEPALIVE TCP_KEEPIDLE
#endif
