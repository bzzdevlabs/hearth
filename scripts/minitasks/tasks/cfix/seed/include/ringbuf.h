#ifndef RINGBUF_H
#define RINGBUF_H
#include <stddef.h>

typedef struct {
    unsigned char *data;
    size_t cap;   /* allocated bytes */
    size_t head;  /* index of the oldest byte */
    size_t len;   /* bytes stored */
} rb_t;

int rb_init(rb_t *rb, size_t cap);
void rb_free(rb_t *rb);
size_t rb_size(const rb_t *rb);
size_t rb_capacity(const rb_t *rb);
size_t rb_space(const rb_t *rb);
size_t rb_write(rb_t *rb, const void *buf, size_t n);
int rb_write_grow(rb_t *rb, const void *buf, size_t n);
size_t rb_read(rb_t *rb, void *out, size_t n);
size_t rb_peek(const rb_t *rb, void *out, size_t n, size_t offset);
size_t rb_skip(rb_t *rb, size_t n);
long rb_find(const rb_t *rb, unsigned char byte);

#endif
