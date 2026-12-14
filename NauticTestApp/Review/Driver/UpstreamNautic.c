#include "UpstreamNautic.h"
#include <libdivecomputer/context.h>
#include <libdivecomputer/custom.h>
#include <libdivecomputer/device.h>
#include <libdivecomputer/iterator.h>
#include <stdio.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static dc_status_t read_bytes(void *p, void *b, size_t n, size_t *actual) {
    NauticTransport *t = p;
    return t->read(t->link, b, n, actual);
}
static dc_status_t write_bytes(void *p, const void *b, size_t n, size_t *actual) {
    NauticTransport *t = p;
    return t->write(t->link, b, n, actual);
}
static dc_status_t set_timeout(void *p, int ms) {
    NauticTransport *t = p;
    return t->timeout(t->link, ms);
}
static int cancelled(void *p) {
    NauticTransport *t = p;
    return t->cancelled(t->link);
}
static dc_status_t wait_ms(void *p, unsigned ms) {
    (void)p;
    usleep(ms * 1000);
    return DC_STATUS_SUCCESS;
}
static void log_line(dc_context_t *ctx, dc_loglevel_t level, const char *file, unsigned line,
                     const char *function, const char *message, void *userdata) {
    struct timeval now;
    gettimeofday(&now, NULL);
    struct tm tm;
    localtime_r(&now.tv_sec, &tm);
    static const char *levels[] = {"NONE","ERROR","WARNING","INFO","DEBUG","ALL"};
    fprintf(userdata, "%02d:%02d:%02d.%03d [libdc %s] %s:%u %s(): %s\n",
            tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(now.tv_usec / 1000),
            level <= DC_LOGLEVEL_ALL ? levels[level] : "?", file, line, function, message);
}
static int count_entry(const unsigned char *data, unsigned size, const unsigned char *fp, unsigned fsize, void *p) {
    (*(unsigned *)p)++;
    return 1;
}
int NauticReviewDownload(NauticTransport *t, bool ocean, const char *path, unsigned *entries) {
    FILE *log = fopen(path, "a");
    if (!log) return DC_STATUS_IO;
    *entries = 0;
    dc_context_t *ctx = NULL;
    dc_iterator_t *it = NULL;
    dc_descriptor_t *desc = NULL;
    dc_iostream_t *io = NULL;
    dc_device_t *dev = NULL;
    static const dc_custom_cbs_t callbacks = {
        .set_timeout = set_timeout, .read = read_bytes, .write = write_bytes, .sleep = wait_ms
    };
    dc_status_t rc = dc_context_new(&ctx);
    if (rc != DC_STATUS_SUCCESS) goto done;
    dc_context_set_loglevel(ctx, DC_LOGLEVEL_ALL);
    dc_context_set_logfunc(ctx, log_line, log);
    rc = dc_descriptor_iterator_new(&it, ctx);
    if (rc != DC_STATUS_SUCCESS) goto done;
    while ((rc = dc_iterator_next(it, &desc)) == DC_STATUS_SUCCESS) {
        if (dc_descriptor_get_type(desc) == DC_FAMILY_SUUNTO_NAUTIC &&
            dc_descriptor_get_model(desc) == (ocean ? 1u : 0u)) break;
        dc_descriptor_free(desc);
        desc = NULL;
    }
    if (rc != DC_STATUS_SUCCESS) goto done;
    rc = dc_custom_open(&io, ctx, DC_TRANSPORT_BLE, &callbacks, t);
    if (rc != DC_STATUS_SUCCESS) goto done;
    rc = dc_device_open(&dev, ctx, desc, io);
    if (rc != DC_STATUS_SUCCESS) goto done;
    dc_device_set_cancel(dev, cancelled, t);
    rc = dc_device_foreach(dev, count_entry, entries);
done:
    if (dev) {
        dc_status_t close_rc = dc_device_close(dev);
        if (rc == DC_STATUS_SUCCESS) rc = close_rc;
    }
    if (io) dc_iostream_close(io);
    if (desc) dc_descriptor_free(desc);
    if (it) dc_iterator_free(it);
    if (ctx) dc_context_free(ctx);
    fprintf(log, "Upstream download finished: status=%d entries=%u\n", rc, *entries);
    if (fclose(log) && rc == DC_STATUS_SUCCESS) return DC_STATUS_IO;
    return rc;
}
