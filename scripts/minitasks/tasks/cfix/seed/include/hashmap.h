#ifndef HASHMAP_H
#define HASHMAP_H
#include <stddef.h>
#include <stdint.h>

typedef struct {
    char *key;
    long value;
    unsigned char state;  /* 0 empty, 1 used, 2 tombstone */
} hm_slot;

typedef struct {
    hm_slot *slots;
    size_t cap;    /* number of slots, a power of two */
    size_t used;   /* live entries */
    size_t tombs;  /* tombstones */
} hm_t;

uint64_t hm_hash(const char *key);
int hm_init(hm_t *h, size_t initial_cap);
void hm_free(hm_t *h);
int hm_put(hm_t *h, const char *key, long value);
int hm_get(const hm_t *h, const char *key, long *out);
int hm_del(hm_t *h, const char *key);
size_t hm_count(const hm_t *h);
size_t hm_tombstones(const hm_t *h);
size_t hm_capacity(const hm_t *h);

#endif
