// ledmquery — fetch an HP LEDM resource over USB (interface class ff/04/01)
// and print the de-chunked XML body to stdout.
//   ledmquery /DevMgmt/ConsumableConfigDyn.xml
//   ledmquery /DevMgmt/ProductStatusDyn.xml
// Exit codes: 0 ok, 2 printer/interface not found, 3 USB error, 4 no/invalid reply.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VID 0x03F0   /* Hewlett-Packard */
#define PID 0x0B2A   /* LaserJet CP1025 */

static void set_int(CFMutableDictionaryRef d, CFStringRef k, int v)
{
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &v);
    CFDictionarySetValue(d, k, n);
    CFRelease(n);
}

static IOUSBInterfaceInterface300 **open_ledm(void)
{
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostInterface");
    set_int(m, CFSTR("idVendor"), VID);
    set_int(m, CFSTR("idProduct"), PID);
    set_int(m, CFSTR("bInterfaceClass"), 255);
    set_int(m, CFSTR("bInterfaceSubClass"), 4);
    set_int(m, CFSTR("bInterfaceProtocol"), 1);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, m);
    if (!svc) return NULL;
    IOCFPlugInInterface **plug = NULL;
    SInt32 score;
    kern_return_t kr = IOCreatePlugInInterfaceForService(svc, kIOUSBInterfaceUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (kr || !plug) return NULL;
    IOUSBInterfaceInterface300 **intf = NULL;
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&intf);
    (*plug)->Release(plug);
    if (!intf) return NULL;
    if ((*intf)->USBInterfaceOpen(intf)) { (*intf)->Release(intf); return NULL; }
    return intf;
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

/* Decode HTTP chunked body in place; returns body length or -1. */
static long dechunk(char *body, size_t len)
{
    char *src = body, *end = body + len, *dst = body;
    while (src < end) {
        char *nl = memchr(src, '\n', end - src);
        if (!nl) break;
        long n = strtol(src, NULL, 16);
        src = nl + 1;
        if (n <= 0) break;
        if (src + n > end) n = end - src;
        memmove(dst, src, n);
        dst += n;
        src += n;
        while (src < end && (*src == '\r' || *src == '\n')) src++;
    }
    return dst - body;
}

int main(int argc, char **argv)
{
    const char *path = argc > 1 ? argv[1] : "/DevMgmt/ConsumableConfigDyn.xml";
    alarm(20); /* hard safety limit */

    IOUSBInterfaceInterface300 **intf = open_ledm();
    if (!intf) { fprintf(stderr, "LEDM interface not available\n"); return 2; }

    UInt8 nep = 0, in = 0, out = 0;
    (*intf)->GetNumEndpoints(intf, &nep);
    for (UInt8 i = 1; i <= nep; i++) {
        UInt8 dir, num, type, interval;
        UInt16 maxp;
        (*intf)->GetPipeProperties(intf, i, &dir, &num, &type, &maxp, &interval);
        if (type == kUSBBulk && dir == kUSBIn && !in) in = i;
        if (type == kUSBBulk && dir == kUSBOut && !out) out = i;
    }
    int rc = 0;
    static char buf[262144];
    size_t total = 0;
    if (!in || !out) { rc = 3; goto done; }

    (*intf)->ClearPipeStallBothEnds(intf, in);
    (*intf)->ClearPipeStallBothEnds(intf, out);

    /* Drain any stale reply left from an earlier, interrupted request. */
    for (int i = 0; i < 512; i++) {
        UInt32 n = 512;
        if ((*intf)->ReadPipeTO(intf, in, buf, &n, 300, 300) || n == 0) break;
    }
    (*intf)->ClearPipeStallBothEnds(intf, in);

    char req[512];
    int len = snprintf(req, sizeof req,
        "GET %s HTTP/1.1\r\nAccept: text/plain\r\nHost:localhost\r\nUser-Agent:PrinterStatus\r\n\r\n", path);
    if ((*intf)->WritePipeTO(intf, out, req, len, 3000, 3000)) { rc = 3; goto done; }

    double deadline = now() + 12;
    int timeouts = 0;
    while (total < sizeof buf - 513 && now() < deadline) {
        UInt32 n = 512;
        IOReturn r = (*intf)->ReadPipeTO(intf, in, buf + total, &n, 2000, 2000);
        if (r) {
            if (total || ++timeouts >= 5) break;
            (*intf)->ClearPipeStallBothEnds(intf, in);
            continue;
        }
        if (n == 0) { usleep(5000); continue; }
        total += n;
        buf[total] = 0;
        /* End of chunked body: a size line of only zeros ("0", or "0000" as this
         * printer zero-pads), followed by a blank line. */
        if (total >= 7 && memcmp(buf + total - 4, "\r\n\r\n", 4) == 0) {
            char *p = buf + total - 5;          /* last char of the size line */
            int zeros = 0;
            while (p > buf && *p == '0') { p--; zeros++; }
            if (zeros && *p == '\n') break;
        }
    }

    char *hdr_end = total ? strstr(buf, "\r\n\r\n") : NULL;
    if (!hdr_end || strncmp(buf, "HTTP/1.", 7) != 0 || !strstr(buf, " 200 ")) { rc = 4; goto done; }
    char *body = hdr_end + 4;
    size_t blen = total - (body - buf);
    long outlen = strstr(buf, "chunked") && strstr(buf, "chunked") < hdr_end
                ? dechunk(body, blen) : (long)blen;
    if (outlen <= 0) { rc = 4; goto done; }
    fwrite(body, 1, outlen, stdout);

done:
    (*intf)->USBInterfaceClose(intf);
    (*intf)->Release(intf);
    if (rc) fprintf(stderr, "ledmquery failed (%d)\n", rc);
    return rc;
}
