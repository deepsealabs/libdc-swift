#pragma once
#include <stdbool.h>
#include <stddef.h>

typedef struct {
    void *link;
    int (*timeout)(void *, int);
    int (*read)(void *, void *, size_t, size_t *);
    int (*write)(void *, const void *, size_t, size_t *);
    bool (*cancelled)(void *);
} NauticTransport;

__attribute__((visibility("default")))
int NauticReviewDownload(NauticTransport *transport, bool ocean, const char *logPath, unsigned *entries);
