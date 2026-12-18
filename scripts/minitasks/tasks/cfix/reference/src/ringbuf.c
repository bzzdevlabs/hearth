#include "ringbuf.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Copy n bytes starting offset bytes after head into out (n <= len - offset). */
static void ring_copy_out(const rb_t *rb, size_t offset, void *out, size_t n) {
    size_t start = (rb->head + offset) % rb->cap;
    size_t first = rb->cap - start;
    if (first > n) first = n;
    memcpy(out, rb->data + start, first);
    memcpy((unsigned char *)out + first, rb->data, n - first);
}

int rb_init(rb_t *rb, size_t cap) {
    if (!rb) return -1;
    memset(rb, 0, sizeof *rb);
    if (cap == 0) return -1;
    rb->data = malloc(cap);
    if (!rb->data) return -1;
    rb->cap = cap;
    return 0;
}

void rb_free(rb_t *rb) {
    if (!rb) return;
    free(rb->data);
    memset(rb, 0, sizeof *rb);
}

size_t rb_size(const rb_t *rb) { return rb ? rb->len : 0; }
size_t rb_capacity(const rb_t *rb) { return rb ? rb->cap : 0; }
size_t rb_space(const rb_t *rb) { return rb ? rb->cap - rb->len : 0; }

size_t rb_write(rb_t *rb, const void *buf, size_t n) {
    if (!rb || !rb->data || !buf || n == 0) return 0;
    size_t space = rb->cap - rb->len;
    if (n > space) n = space;
    size_t tail = (rb->head + rb->len) % rb->cap;
    size_t first = rb->cap - tail;
    if (first > n) first = n;
    memcpy(rb->data + tail, buf, first);
    memcpy(rb->data, (const unsigned char *)buf + first, n - first);
    rb->len += n;
    return n;
}

int rb_write_grow(rb_t *rb, const void *buf, size_t n) {
    if (!rb || !rb->data) return -1;
    if (n == 0) return 0;
    if (!buf) return -1;
    if (n > SIZE_MAX - rb->len) return -1;
    size_t need = rb->len + n;
    if (need > rb->cap) {
        size_t cap = rb->cap;
        while (cap < need) {
            if (cap > SIZE_MAX / 2) return -1;
            cap *= 2;
        }
        unsigned char *nd = malloc(cap);
        if (!nd) return -1;
        ring_copy_out(rb, 0, nd, rb->len);
        free(rb->data);
        rb->data = nd;
        rb->cap = cap;
        rb->head = 0;
    }
    rb_write(rb, buf, n);
    return 0;
}

size_t rb_read(rb_t *rb, void *out, size_t n) {
    if (!rb || !rb->data || !out) return 0;
    if (n > rb->len) n = rb->len;
    if (n == 0) return 0;
    ring_copy_out(rb, 0, out, n);
    rb->head = (rb->head + n) % rb->cap;
    rb->len -= n;
    return n;
}

size_t rb_peek(const rb_t *rb, void *out, size_t n, size_t offset) {
    if (!rb || !rb->data || !out || offset >= rb->len) return 0;
    if (n > rb->len - offset) n = rb->len - offset;
    if (n == 0) return 0;
    ring_copy_out(rb, offset, out, n);
    return n;
}

size_t rb_skip(rb_t *rb, size_t n) {
    if (!rb || !rb->data) return 0;
    if (n > rb->len) n = rb->len;
    rb->head = (rb->head + n) % rb->cap;
    rb->len -= n;
    return n;
}

long rb_find(const rb_t *rb, unsigned char byte) {
    if (!rb || !rb->data) return -1;
    for (size_t i = 0; i < rb->len; i++)
        if (rb->data[(rb->head + i) % rb->cap] == byte) return (long)i;
    return -1;
}
