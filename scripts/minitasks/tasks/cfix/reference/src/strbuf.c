#include "strbuf.h"
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Make room for extra more characters plus the NUL. */
static int sb_reserve(sb_t *sb, size_t extra) {
    if (extra > SIZE_MAX - sb->len - 1) return -1;
    size_t need = sb->len + extra + 1;
    if (need <= sb->cap) return 0;
    size_t cap = sb->cap ? sb->cap : 16;
    while (cap < need) {
        if (cap > SIZE_MAX / 2) { cap = need; break; }
        cap *= 2;
    }
    char *nd = realloc(sb->data, cap);
    if (!nd) return -1;
    sb->data = nd;
    sb->cap = cap;
    return 0;
}

int sb_init(sb_t *sb) {
    if (!sb) return -1;
    memset(sb, 0, sizeof *sb);
    sb->data = calloc(16, 1);
    if (!sb->data) return -1;
    sb->cap = 16;
    return 0;
}

void sb_free(sb_t *sb) {
    if (!sb) return;
    free(sb->data);
    memset(sb, 0, sizeof *sb);
}

void sb_clear(sb_t *sb) {
    if (!sb || !sb->data) return;
    sb->len = 0;
    sb->data[0] = '\0';
}

int sb_appendn(sb_t *sb, const char *s, size_t n) {
    if (!sb || !sb->data) return -1;
    if (!s || n == 0) return 0;
    uintptr_t p = (uintptr_t)s, base = (uintptr_t)sb->data;
    int inside = p >= base && p < base + sb->cap;
    size_t off = inside ? (size_t)(p - base) : 0;
    if (sb_reserve(sb, n) != 0) return -1;
    if (inside) s = sb->data + off;
    memmove(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
    return 0;
}

int sb_append(sb_t *sb, const char *s) {
    if (!s) return (sb && sb->data) ? 0 : -1;
    return sb_appendn(sb, s, strlen(s));
}

int sb_appendf(sb_t *sb, const char *fmt, ...) {
    if (!sb || !sb->data || !fmt) return -1;
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n < 0 || sb_reserve(sb, (size_t)n) != 0) { va_end(ap2); return -1; }
    vsnprintf(sb->data + sb->len, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    sb->len += (size_t)n;
    return 0;
}

int sb_insert(sb_t *sb, size_t pos, const char *s) {
    if (!sb || !sb->data || pos > sb->len) return -1;
    if (!s || !*s) return 0;
    size_t n = strlen(s);
    if (sb_reserve(sb, n) != 0) return -1;
    memmove(sb->data + pos + n, sb->data + pos, sb->len - pos + 1);
    memcpy(sb->data + pos, s, n);
    sb->len += n;
    return 0;
}

size_t sb_replace_all(sb_t *sb, const char *from, const char *to) {
    if (!sb || !sb->data || !from || !*from) return 0;
    if (!to) to = "";
    size_t flen = strlen(from), tlen = strlen(to), count = 0;
    for (const char *p = sb->data, *q; (q = strstr(p, from)) != NULL; p = q + flen) count++;
    if (count == 0) return 0;
    size_t nlen = sb->len - count * flen + count * tlen;
    char *out = malloc(nlen + 1), *w = out;
    if (!out) return SIZE_MAX;
    const char *p = sb->data, *q;
    while ((q = strstr(p, from)) != NULL) {
        memcpy(w, p, (size_t)(q - p)); w += q - p;
        memcpy(w, to, tlen); w += tlen;
        p = q + flen;
    }
    strcpy(w, p);
    free(sb->data);
    sb->data = out;
    sb->len = nlen;
    sb->cap = nlen + 1;
    return count;
}

void sb_split_free(char **parts, size_t count) {
    if (!parts) return;
    for (size_t i = 0; i < count; i++) free(parts[i]);
    free(parts);
}

char **sb_split(const char *s, char sep, size_t *count) {
    if (count) *count = 0;
    if (!s || !count || sep == '\0') return NULL;
    size_t n = 1;
    for (const char *p = s; *p; p++) if (*p == sep) n++;
    char **out = calloc(n, sizeof *out);
    if (!out) return NULL;
    const char *start = s;
    for (size_t i = 0; i < n; i++) {
        const char *end = start;
        while (*end && *end != sep) end++;
        out[i] = malloc((size_t)(end - start) + 1);
        if (!out[i]) { sb_split_free(out, n); return NULL; }
        memcpy(out[i], start, (size_t)(end - start));
        out[i][end - start] = '\0';
        start = end + 1;
    }
    *count = n;
    return out;
}
