/*
 * ftd2xx.dll shim for PCLink G5 under CrossOver/Wine on macOS.
 *
 * Implements the 10 D2XX entry points PCLink imports (by ordinal) and
 * forwards them over TCP to the pyftdi daemon on 127.0.0.1:45301, which
 * owns the real FTDI chip (VID 0403 PID 7069) in macOS user space.
 *
 * Channels: one control socket (text commands), one data socket (raw
 * byte stream). First byte after connect selects 'C' or 'D'.
 *
 * Build (mingw, 32-bit to match PCLink.exe):
 *   i686-w64-mingw32-gcc -shared -O2 -o ftd2xx.dll ftd2xx_shim.c \
 *       ftd2xx.def -lws2_32 -Wl,--enable-stdcall-fixup -static-libgcc
 */
#include <winsock2.h>
#include <windows.h>
#include <stdio.h>
#include <string.h>

typedef ULONG FT_STATUS;
typedef PVOID FT_HANDLE;

#define FT_OK                0
#define FT_DEVICE_NOT_FOUND  2
#define FT_DEVICE_NOT_OPENED 3
#define FT_IO_ERROR          4

#define DAEMON_HOST "127.0.0.1"
#define DAEMON_PORT 45301

#define RING_SIZE (1 << 20)  /* 1 MB rx ring */

static CRITICAL_SECTION g_lock;      /* guards control transactions */
static CRITICAL_SECTION g_ring_lock; /* guards rx ring */
static SOCKET g_ctrl = INVALID_SOCKET;
static SOCKET g_data = INVALID_SOCKET;
static DWORD g_read_timeout = 300;   /* D2XX default */
static char g_serial[16] = "LINKECU";
static char g_desc[64] = "Link ECU";
static int g_devcount = 0;

static unsigned char g_ring[RING_SIZE];
static volatile DWORD g_head = 0, g_tail = 0; /* head=write, tail=read */

static FILE *g_log = NULL;
static void logf_(const char *fmt, ...)
{
    va_list ap;
    if (!g_log) {
        char path[MAX_PATH];
        GetTempPathA(MAX_PATH, path);
        strcat(path, "ftd2xx_shim.log");
        g_log = fopen(path, "a");
        if (!g_log) return;
        setvbuf(g_log, NULL, _IONBF, 0);
    }
    va_start(ap, fmt);
    vfprintf(g_log, fmt, ap);
    va_end(ap);
    fputc('\n', g_log);
}

static SOCKET dial(char tag)
{
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    struct sockaddr_in sa;
    if (s == INVALID_SOCKET) return INVALID_SOCKET;
    memset(&sa, 0, sizeof sa);
    sa.sin_family = AF_INET;
    sa.sin_port = htons(DAEMON_PORT);
    sa.sin_addr.s_addr = inet_addr(DAEMON_HOST);
    if (connect(s, (struct sockaddr *)&sa, sizeof sa) != 0) {
        closesocket(s);
        return INVALID_SOCKET;
    }
    send(s, &tag, 1, 0);
    if (tag == 'D') {
        int one = 1;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (char *)&one, sizeof one);
        u_long nb = 1;
        ioctlsocket(s, FIONBIO, &nb); /* data socket is non-blocking */
    }
    return s;
}

/* Send a control command, receive one response line into resp. */
static int ctrl_cmd(const char *cmd, char *resp, int resplen)
{
    int n, used = 0;
    EnterCriticalSection(&g_lock);
    if (g_ctrl == INVALID_SOCKET) {
        g_ctrl = dial('C');
        if (g_ctrl == INVALID_SOCKET) {
            LeaveCriticalSection(&g_lock);
            logf_("ctrl: daemon unreachable");
            return -1;
        }
    }
    send(g_ctrl, cmd, (int)strlen(cmd), 0);
    send(g_ctrl, "\n", 1, 0);
    for (;;) {
        if (used >= resplen - 1) break;
        n = recv(g_ctrl, resp + used, 1, 0);
        if (n <= 0) {
            closesocket(g_ctrl);
            g_ctrl = INVALID_SOCKET;
            LeaveCriticalSection(&g_lock);
            return -1;
        }
        if (resp[used] == '\n') break;
        used++;
    }
    resp[used] = 0;
    LeaveCriticalSection(&g_lock);
    logf_("ctrl: %s -> %s", cmd, resp);
    return 0;
}

/* Drain whatever the data socket has into the ring buffer. */
static void drain_data(void)
{
    char buf[8192];
    if (g_data == INVALID_SOCKET) return;
    for (;;) {
        int n = recv(g_data, buf, sizeof buf, 0);
        if (n <= 0) break;
        EnterCriticalSection(&g_ring_lock);
        for (int i = 0; i < n; i++) {
            DWORD next = (g_head + 1) % RING_SIZE;
            if (next == g_tail) break; /* full: drop oldest-avoiding */
            g_ring[g_head] = (unsigned char)buf[i];
            g_head = next;
        }
        LeaveCriticalSection(&g_ring_lock);
    }
}

static DWORD ring_avail(void)
{
    return (g_head + RING_SIZE - g_tail) % RING_SIZE;
}

static DWORD ring_pop(unsigned char *dst, DWORD want)
{
    DWORD got = 0;
    EnterCriticalSection(&g_ring_lock);
    while (got < want && g_tail != g_head) {
        dst[got++] = g_ring[g_tail];
        g_tail = (g_tail + 1) % RING_SIZE;
    }
    LeaveCriticalSection(&g_ring_lock);
    return got;
}

static void ring_clear(void)
{
    EnterCriticalSection(&g_ring_lock);
    g_tail = g_head;
    LeaveCriticalSection(&g_ring_lock);
}

/* ------------------------------------------------------------------ */

FT_STATUS WINAPI FT_CreateDeviceInfoList(LPDWORD lpdwNumDevs)
{
    char resp[128];
    g_devcount = 0;
    if (ctrl_cmd("ENUM", resp, sizeof resp) == 0 &&
        strncmp(resp, "OK ", 3) == 0) {
        char *p = resp + 3;
        g_devcount = atoi(p);
        char *info = strchr(p, ' ');
        if (info) {
            char *bar = strchr(++info, '|');
            if (bar) {
                *bar = 0;
                lstrcpynA(g_serial, info, sizeof g_serial);
                lstrcpynA(g_desc, bar + 1, sizeof g_desc);
            }
        }
    }
    if (lpdwNumDevs) *lpdwNumDevs = (DWORD)g_devcount;
    logf_("FT_CreateDeviceInfoList -> %d", g_devcount);
    return FT_OK;
}

FT_STATUS WINAPI FT_GetDeviceInfoDetail(DWORD dwIndex, LPDWORD lpdwFlags,
                                        LPDWORD lpdwType, LPDWORD lpdwID,
                                        LPDWORD lpdwLocId, LPSTR pcSerial,
                                        LPSTR pcDesc, FT_HANDLE *pftHandle)
{
    logf_("FT_GetDeviceInfoDetail(%lu)", dwIndex);
    if ((int)dwIndex >= g_devcount) return FT_DEVICE_NOT_FOUND;
    if (lpdwFlags) *lpdwFlags = 2;            /* FT_FLAGS_HISPEED */
    if (lpdwType)  *lpdwType = 8;             /* FT_DEVICE_232H   */
    if (lpdwID)    *lpdwID = 0x04037069;      /* VID<<16 | PID    */
    if (lpdwLocId) *lpdwLocId = 0x100;
    if (pcSerial)  lstrcpynA(pcSerial, g_serial, 16);
    if (pcDesc)    lstrcpynA(pcDesc, g_desc, 64);
    if (pftHandle) *pftHandle = NULL;
    return FT_OK;
}

FT_STATUS WINAPI FT_Open(int deviceNumber, FT_HANDLE *pHandle)
{
    char resp[128];
    logf_("FT_Open(%d)", deviceNumber);
    if (ctrl_cmd("OPEN", resp, sizeof resp) != 0 ||
        strncmp(resp, "OK", 2) != 0)
        return FT_DEVICE_NOT_FOUND;
    if (g_data != INVALID_SOCKET) closesocket(g_data);
    g_data = dial('D');
    if (g_data == INVALID_SOCKET) return FT_DEVICE_NOT_FOUND;
    ring_clear();
    if (pHandle) *pHandle = (FT_HANDLE)(ULONG_PTR)0x51;
    return FT_OK;
}

FT_STATUS WINAPI FT_Close(FT_HANDLE h)
{
    char resp[64];
    logf_("FT_Close");
    ctrl_cmd("CLOSE", resp, sizeof resp);
    if (g_data != INVALID_SOCKET) {
        closesocket(g_data);
        g_data = INVALID_SOCKET;
    }
    return FT_OK;
}

FT_STATUS WINAPI FT_Read(FT_HANDLE h, LPVOID buf, DWORD n, LPDWORD ret)
{
    DWORD deadline = GetTickCount() +
        (g_read_timeout ? g_read_timeout : INFINITE);
    if (g_data == INVALID_SOCKET) return FT_DEVICE_NOT_OPENED;
    for (;;) {
        drain_data();
        if (ring_avail() >= n) break;
        if (g_read_timeout && (LONG)(GetTickCount() - deadline) >= 0) break;
        Sleep(1);
    }
    DWORD got = ring_pop((unsigned char *)buf, n);
    if (ret) *ret = got;
    return FT_OK;
}

FT_STATUS WINAPI FT_Write(FT_HANDLE h, LPVOID buf, DWORD n, LPDWORD ret)
{
    const char *p = (const char *)buf;
    DWORD left = n;
    if (g_data == INVALID_SOCKET) return FT_DEVICE_NOT_OPENED;
    while (left) {
        int w = send(g_data, p, (int)left, 0);
        if (w == SOCKET_ERROR) {
            if (WSAGetLastError() == WSAEWOULDBLOCK) { Sleep(1); continue; }
            return FT_IO_ERROR;
        }
        p += w;
        left -= (DWORD)w;
    }
    if (ret) *ret = n;
    return FT_OK;
}

FT_STATUS WINAPI FT_SetBaudRate(FT_HANDLE h, ULONG baud)
{
    char cmd[64], resp[64];
    sprintf(cmd, "BAUD %lu", baud);
    ctrl_cmd(cmd, resp, sizeof resp);
    return FT_OK;
}

FT_STATUS WINAPI FT_SetDataCharacteristics(FT_HANDLE h, UCHAR bits,
                                           UCHAR stop, UCHAR parity)
{
    char cmd[64], resp[64];
    sprintf(cmd, "LINE %u %u %u", bits, stop, parity);
    ctrl_cmd(cmd, resp, sizeof resp);
    return FT_OK;
}

FT_STATUS WINAPI FT_SetTimeouts(FT_HANDLE h, ULONG r, ULONG w)
{
    logf_("FT_SetTimeouts(%lu, %lu)", r, w);
    g_read_timeout = r;
    return FT_OK;
}

FT_STATUS WINAPI FT_Purge(FT_HANDLE h, ULONG mask)
{
    char resp[64];
    logf_("FT_Purge(%lu)", mask);
    ctrl_cmd("PURGE", resp, sizeof resp);
    drain_data();
    ring_clear();
    return FT_OK;
}

BOOL WINAPI DllMain(HINSTANCE inst, DWORD reason, LPVOID reserved)
{
    if (reason == DLL_PROCESS_ATTACH) {
        WSADATA wsa;
        DisableThreadLibraryCalls(inst);
        InitializeCriticalSection(&g_lock);
        InitializeCriticalSection(&g_ring_lock);
        WSAStartup(MAKEWORD(2, 2), &wsa);
        logf_("=== shim loaded ===");
    }
    return TRUE;
}
