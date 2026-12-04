/*
 * rastertozjs - CUPS filter for the HP LaserJet (Pro) CP1025 on macOS.
 *
 * Reads CUPS raster (from macOS's cgpdftoraster), dithers each page to
 * 1-bit, and pipes it to foo2zjs, which produces the printer's ZjStream.
 *   Gray raster -> PBM (P4) pages        -> foo2zjs (mono)
 *   RGB raster  -> pksmraw (4 x P4: CMYK) -> foo2zjs -c (color)
 *
 * Usage (as a CUPS filter): rastertozjs job user title copies options [file]
 */
#include <cups/cups.h>
#include <cups/raster.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef FOO2ZJS
#define FOO2ZJS "/Library/Printers/foo2zjs/foo2zjs"
#endif

typedef struct { double w, h; int code; } paper_t;
static const paper_t papers[] = {
    {612, 792, 1},  /* Letter */
    {612, 1008, 5}, /* Legal */
    {522, 756, 7},  /* Executive */
    {595, 842, 9},  /* A4 */
    {420, 595, 11}, /* A5 */
    {516, 729, 13}, /* B5 (JIS) */
    {297, 684, 20}, /* Env #10 */
    {312, 624, 27}, /* Env DL */
    {459, 649, 28}, /* Env C5 */
    {499, 709, 34}, /* Env B5 */
    {279, 540, 37}, /* Env Monarch */
    {297, 420, 70}, /* A6 */
};

static int paper_code(double w, double h)
{
    for (size_t i = 0; i < sizeof papers / sizeof papers[0]; i++)
        if (abs((int)(w - papers[i].w)) <= 3 && abs((int)(h - papers[i].h)) <= 3)
            return papers[i].code;
    fprintf(stderr, "WARNING: Unknown page size %.0fx%.0f pt, using A4\n", w, h);
    return 9;
}

/* Floyd-Steinberg error diffusion of one row of ink values (0=none,255=full)
 * into packed 1-bit output (1 = put toner). err/nerr are width+2 ints. */
static void dither_row(const unsigned char *ink, int w, int *err, int *nerr,
                       unsigned char *out)
{
    memset(out, 0, (w + 7) / 8);
    memset(nerr, 0, (w + 2) * sizeof(int));
    for (int x = 0; x < w; x++) {
        int v = ink[x] + err[x + 1] / 16;
        int on = v >= 128;
        int e = v - (on ? 255 : 0);
        if (on) out[x >> 3] |= 0x80 >> (x & 7);
        err[x + 2] += e * 7;
        nerr[x] += e * 3;
        nerr[x + 1] += e * 5;
        nerr[x + 2] += e * 1;
    }
}

static void swap(int **a, int **b) { int *t = *a; *a = *b; *b = t; }

static pid_t start_foo2zjs(const cups_page_header2_t *h, int color, int copies,
                           const char *user, const char *title, FILE **pipe_out)
{
    int fds[2];
    if (pipe(fds) < 0) { perror("ERROR: pipe"); return -1; }
    pid_t pid = fork();
    if (pid < 0) { perror("ERROR: fork"); return -1; }
    if (pid == 0) {
        char res[32], dim[32], pap[16], ncopies[16];
        int xres = h->HWResolution[0], yres = h->HWResolution[1];
        snprintf(res, sizeof res, "-r%dx%d", xres, yres);
        snprintf(dim, sizeof dim, "-g%ux%u", h->cupsWidth, h->cupsHeight);
        snprintf(pap, sizeof pap, "-p%d", paper_code(h->PageSize[0], h->PageSize[1]));
        snprintf(ncopies, sizeof ncopies, "-n%d", copies);
        /* Unprintable margins (from foo2zjs-wrapper for model 3): 192x96 @1200x600.
         * macOS's cgpdftoraster usually renders only the PPD's ImageableArea
         * (which already excludes these margins); clip only if we got a full page. */
        int mx = 192 * xres / 1200, my = 96 * yres / 600;
        int fullw = (int)(h->PageSize[0] * xres / 72.0 + 0.5);
        if ((int)h->cupsWidth < fullw - mx) mx = my = 0;
        char ul[32], lr[32];
        snprintf(ul, sizeof ul, "%dx%d", mx, my);
        snprintf(lr, sizeof lr, "%dx%d", mx, my);
        char *argv[32]; int n = 0;
        argv[n++] = "foo2zjs";
        argv[n++] = res; argv[n++] = dim; argv[n++] = pap;
        argv[n++] = "-m1"; argv[n++] = ncopies; argv[n++] = "-d1"; argv[n++] = "-s7";
        argv[n++] = "-z3"; argv[n++] = "-P"; argv[n++] = "-L0";
        argv[n++] = "-u"; argv[n++] = ul; argv[n++] = "-l"; argv[n++] = lr;
        argv[n++] = "-T3";
        if (color) argv[n++] = "-c";
        argv[n++] = "-J"; argv[n++] = (char *)(title ? title : "");
        argv[n++] = "-U"; argv[n++] = (char *)(user ? user : "");
        argv[n] = NULL;
        dup2(fds[0], 0);
        close(fds[0]); close(fds[1]);
        execv(FOO2ZJS, argv);
        perror("ERROR: exec foo2zjs");
        _exit(127);
    }
    close(fds[0]);
    *pipe_out = fdopen(fds[1], "w");
    return pid;
}

int main(int argc, char *argv[])
{
    if (argc < 6 || argc > 7) {
        fputs("Usage: rastertozjs job user title copies options [file]\n", stderr);
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    int fd = 0;
    if (argc == 7 && (fd = open(argv[6], O_RDONLY)) < 0) {
        perror("ERROR: Unable to open raster file");
        return 1;
    }
    cups_raster_t *ras = cupsRasterOpen(fd, CUPS_RASTER_READ);
    if (!ras) { fputs("ERROR: Not a CUPS raster stream\n", stderr); return 1; }

    cups_page_header2_t h;
    FILE *out = NULL;
    pid_t child = -1;
    int color = -1, page = 0;
    int copies = 1; /* CUPS generates copies upstream (cupsManualCopies) */

    while (cupsRasterReadHeader2(ras, &h)) {
        page++;
        unsigned w = h.cupsWidth, ht = h.cupsHeight, bpl = h.cupsBytesPerLine;
        int cs = h.cupsColorSpace, bpc = h.cupsBitsPerColor;
        int is_rgb = (cs == CUPS_CSPACE_RGB || cs == CUPS_CSPACE_SRGB);
        int is_gray = (cs == CUPS_CSPACE_W || cs == CUPS_CSPACE_SW || cs == CUPS_CSPACE_K);
        if (bpc != 8 || h.cupsColorOrder != CUPS_ORDER_CHUNKED || (!is_rgb && !is_gray)) {
            fprintf(stderr, "ERROR: Unsupported raster (colorspace %d, %d bits, order %d)\n",
                    cs, bpc, h.cupsColorOrder);
            return 1;
        }
        if (h.cupsBitsPerPixel != (unsigned)(is_rgb ? 24 : 8)) {
            fprintf(stderr, "ERROR: Unsupported raster bits per pixel %u\n", h.cupsBitsPerPixel);
            return 1;
        }
        if (child < 0) {
            color = is_rgb;
            child = start_foo2zjs(&h, color, copies, argv[2], argv[3], &out);
            if (child < 0 || !out) return 1;
        } else if (color != is_rgb) {
            fputs("ERROR: Mixed color and gray pages are not supported\n", stderr);
            return 1;
        }
        fprintf(stderr, "INFO: Printing page %d (%ux%u, %s)\n", page, w, ht,
                color ? "color" : "gray");

        unsigned obpl = (w + 7) / 8;
        int np = color ? 4 : 1;
        unsigned char *line = malloc(bpl);
        unsigned char *ink[4], *plane[4];
        int *err[4], *nerr[4];
        for (int p = 0; p < np; p++) {
            ink[p] = malloc(w);
            plane[p] = calloc(obpl, ht);
            err[p] = calloc(w + 2, sizeof(int));
            nerr[p] = calloc(w + 2, sizeof(int));
            if (!ink[p] || !plane[p] || !err[p] || !nerr[p]) {
                fputs("ERROR: Out of memory\n", stderr);
                return 1;
            }
        }
        for (unsigned y = 0; y < ht; y++) {
            if (cupsRasterReadPixels(ras, line, bpl) != bpl) {
                fprintf(stderr, "ERROR: Short raster data on page %d\n", page);
                return 1;
            }
            if (!color) {
                for (unsigned x = 0; x < w; x++)
                    ink[0][x] = (cs == CUPS_CSPACE_K) ? line[x] : 255 - line[x];
            } else {
                for (unsigned x = 0; x < w; x++) {
                    int r = line[3 * x], g = line[3 * x + 1], b = line[3 * x + 2];
                    int mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
                    int k = 255 - mx;
                    if (mx == 0) {
                        ink[0][x] = ink[1][x] = ink[2][x] = 0;
                    } else {
                        ink[0][x] = (unsigned char)((mx - r) * 255 / mx);
                        ink[1][x] = (unsigned char)((mx - g) * 255 / mx);
                        ink[2][x] = (unsigned char)((mx - b) * 255 / mx);
                    }
                    ink[3][x] = (unsigned char)k;
                }
            }
            for (int p = 0; p < np; p++) {
                dither_row(ink[p], w, err[p], nerr[p], plane[p] + (size_t)y * obpl);
                swap(&err[p], &nerr[p]);
            }
        }
        /* PBM for gray; pksmraw (C, M, Y, K as consecutive PBMs) for color */
        for (int p = 0; p < np; p++) {
            fprintf(out, "P4\n%u %u\n", w, ht);
            fwrite(plane[p], obpl, ht, out);
        }
        fflush(out);
        fprintf(stderr, "PAGE: %d %d\n", page, copies);
        for (int p = 0; p < np; p++) { free(ink[p]); free(plane[p]); free(err[p]); free(nerr[p]); }
        free(line);
    }
    cupsRasterClose(ras);
    if (fd) close(fd);
    if (page == 0) { fputs("ERROR: No pages found\n", stderr); return 1; }

    fclose(out);
    int status = 0;
    waitpid(child, &status, 0);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "ERROR: foo2zjs failed (status %d)\n", status);
        return 1;
    }
    return 0;
}
