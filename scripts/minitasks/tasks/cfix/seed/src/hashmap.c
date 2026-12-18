#include "hashmap.h"
#include <stdlib.h>
#include <string.h>

enum { HM_EMPTY = 0, HM_USED = 1, HM_TOMB = 2 };

uint64_t hm_hash(const char *key) {
    uint64_t h = 1469598103934665603ULL;
    for (; *key; key++) {
        h ^= (unsigned char)*key;
        h *= 1099511628211ULL;
    }
    return h;
}

int hm_init(hm_t *h, size_t initial_cap) {
    if (!h) return -1;
    memset(h, 0, sizeof *h);
    size_t cap = 8;
    while (cap < initial_cap) {
        if (cap > SIZE_MAX / 2 / sizeof(hm_slot)) return -1;
        cap *= 2;
    }
    h->slots = calloc(cap, sizeof *h->slots);
    if (!h->slots) return -1;
    h->cap = cap;
    return 0;
}

void hm_free(hm_t *h) {
    if (!h) return;
    for (size_t i = 0; i < h->cap && h->slots; i++)
        if (h->slots[i].state == HM_USED) free(h->slots[i].key);
    free(h->slots);
    memset(h, 0, sizeof *h);
}

static long hm_find(const hm_t *h, const char *key) {
    if (h->cap == 0) return -1;
    size_t mask = h->cap - 1, i = (size_t)hm_hash(key) & mask;
    for (;;) {
        const hm_slot *s = &h->slots[i];
        if (s->state == HM_EMPTY) return -1;
        if (s->state == HM_USED && strcmp(s->key, key) == 0) return (long)i;
        i = (i + 1) & mask;
    }
}

/* Rebuild the table with newcap slots; drops every tombstone. */
static int hm_rehash(hm_t *h, size_t newcap) {
    hm_slot *ns = calloc(newcap, sizeof *ns);
    if (!ns) return -1;
    for (size_t i = 0; i < h->cap; i++) {
        if (h->slots[i].state != HM_USED) continue;
        size_t j = (size_t)hm_hash(h->slots[i].key) & (newcap - 1);
        while (ns[j].state != HM_EMPTY) j = (j + 1) & (newcap - 1);
        ns[j] = h->slots[i];
    }
    free(h->slots);
    h->slots = ns;
    h->cap = newcap;
    h->tombs = 0;
    return 0;
}

int hm_put(hm_t *h, const char *key, long value) {
    if (!h || !h->slots || !key) return -1;
    long f = -1;
    size_t mask0 = h->cap - 1;
    for (size_t i = (size_t)hm_hash(key) & mask0, n = 0; n < h->cap && h->slots[i].state == HM_USED; i = (i + 1) & mask0, n++)
        if (strcmp(h->slots[i].key, key) == 0) { f = (long)i; break; }
    if (f >= 0) {
        h->slots[f].value = value;
        h->used++;
        return 0;
    }
    if ((h->used + 1) * 4 > h->cap * 3) {
        size_t nc = h->cap;
        if ((h->used + 1) * 2 > h->cap) nc *= 2;
        if (hm_rehash(h, nc) != 0) return -1;
    }
    size_t len = strlen(key) + 1;
    char *k = malloc(len);
    if (!k) return -1;
    memcpy(k, key, len);
    size_t mask = h->cap - 1, i = (size_t)hm_hash(key) & mask;
    while (h->slots[i].state == HM_USED) i = (i + 1) & mask;
    if (h->slots[i].state == HM_TOMB) h->tombs--;
    h->slots[i].key = k;
    h->slots[i].value = value;
    h->slots[i].state = HM_USED;
    h->used++;
    return 0;
}

int hm_get(const hm_t *h, const char *key, long *out) {
    if (!h || !h->slots || !key) return 0;
    long f = hm_find(h, key);
    if (f < 0) return 0;
    if (out) *out = h->slots[f].value;
    return 1;
}

int hm_del(hm_t *h, const char *key) {
    if (!h || !h->slots || !key) return 0;
    long f = hm_find(h, key);
    if (f < 0) return 0;
    free(h->slots[f].key);
    h->slots[f].key = NULL;
    h->slots[f].state = HM_TOMB;
    h->used--;
    h->tombs++;
    return 1;
}

size_t hm_count(const hm_t *h) { return h ? h->used : 0; }
size_t hm_tombstones(const hm_t *h) { return h ? h->tombs : 0; }
size_t hm_capacity(const hm_t *h) { return h ? h->cap : 0; }
