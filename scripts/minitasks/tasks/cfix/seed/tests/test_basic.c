/* Visible tests. Each case runs in its own process: `make test` runs them all. */
#include "hashmap.h"
#include "ringbuf.h"
#include "strbuf.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "    %s:%d: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

static void rb_basic(void) {
    rb_t rb; CHECK(rb_init(&rb, 8) == 0);
    CHECK(rb_write(&rb, "hello", 5) == 5 && rb_size(&rb) == 5 && rb_space(&rb) == 3);
    char out[16] = {0};
    CHECK(rb_read(&rb, out, 3) == 3 && memcmp(out, "hel", 3) == 0);
    CHECK(rb_read(&rb, out, 10) == 2 && memcmp(out, "lo", 2) == 0);
    CHECK(rb_size(&rb) == 0);
    rb_free(&rb);
}
static void rb_wrap(void) {
    rb_t rb; CHECK(rb_init(&rb, 8) == 0);
    char out[16];
    CHECK(rb_write(&rb, "abcdef", 6) == 6 && rb_read(&rb, out, 5) == 5);
    CHECK(rb_write(&rb, "ghijk", 5) == 5);
    CHECK(rb_size(&rb) == 6 && rb_read(&rb, out, 6) == 6 && memcmp(out, "fghijk", 6) == 0);
    rb_free(&rb);
}
static void rb_partial(void) {
    rb_t rb; CHECK(rb_init(&rb, 4) == 0);
    CHECK(rb_write(&rb, "abcdef", 6) == 4 && rb_write(&rb, "x", 1) == 0 && rb_space(&rb) == 0);
    rb_free(&rb);
}
static void rb_peek_skip(void) {
    rb_t rb; CHECK(rb_init(&rb, 8) == 0);
    char out[16] = {0};
    CHECK(rb_write(&rb, "abcdef", 6) == 6);
    CHECK(rb_peek(&rb, out, 3, 0) == 3 && memcmp(out, "abc", 3) == 0 && rb_size(&rb) == 6);
    CHECK(rb_skip(&rb, 2) == 2 && rb_find(&rb, 'e') == 2 && rb_find(&rb, 'z') == -1);
    rb_free(&rb);
}
static void rb_grow_plain(void) {
    rb_t rb; CHECK(rb_init(&rb, 4) == 0);
    CHECK(rb_write_grow(&rb, "abcdef", 6) == 0 && rb_capacity(&rb) == 8 && rb_size(&rb) == 6);
    char out[8]; CHECK(rb_read(&rb, out, 6) == 6 && memcmp(out, "abcdef", 6) == 0);
    rb_free(&rb);
}
static void sb_basic(void) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb.len == 0 && strcmp(sb.data, "") == 0);
    CHECK(sb_append(&sb, "foo") == 0 && sb_append(&sb, "bar") == 0 && strcmp(sb.data, "foobar") == 0 && sb.len == 6);
    CHECK(sb_appendn(&sb, "bazqux", 3) == 0 && strcmp(sb.data, "foobarbaz") == 0);
    sb_free(&sb);
}
static void sb_grow(void) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    for (int i = 0; i < 100; i++) CHECK(sb_append(&sb, "ab") == 0);
    CHECK(sb.len == 200 && strlen(sb.data) == 200);
    sb_free(&sb);
}
static void sb_format(void) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    CHECK(sb_appendf(&sb, "%d-%s", 42, "xyz") == 0);
    CHECK(strcmp(sb.data, "42-xyz") == 0 && sb.len == 6);
    sb_free(&sb);
}
static void sb_insert_basic(void) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "hello") == 0);
    CHECK(sb_insert(&sb, 0, ">> ") == 0 && strcmp(sb.data, ">> hello") == 0);
    CHECK(sb_insert(&sb, 99, "x") == -1 && strcmp(sb.data, ">> hello") == 0);
    sb_free(&sb);
}
static void sb_replace_basic(void) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "one two one") == 0);
    CHECK(sb_replace_all(&sb, "one", "1") == 2 && strcmp(sb.data, "1 two 1") == 0 && sb.len == 7);
    CHECK(sb_replace_all(&sb, "zzz", "y") == 0);
    sb_free(&sb);
}
static void sb_split_basic(void) {
    size_t n; char **p = sb_split("a,,b,", ',', &n);
    CHECK(p && n == 4 && strcmp(p[0], "a") == 0 && strcmp(p[1], "") == 0 && strcmp(p[3], "") == 0);
    sb_split_free(p, n);
}
static void hm_basic(void) {
    hm_t h; CHECK(hm_init(&h, 0) == 0 && hm_capacity(&h) == 8);
    long v = 0;
    CHECK(hm_put(&h, "a", 1) == 0 && hm_put(&h, "b", 2) == 0);
    CHECK(hm_get(&h, "a", &v) == 1 && v == 1 && hm_get(&h, "zz", &v) == 0);
    CHECK(hm_del(&h, "a") == 1 && hm_get(&h, "a", NULL) == 0 && hm_del(&h, "a") == 0);
    CHECK(hm_count(&h) == 1);
    hm_free(&h);
}
static void hm_overwrite(void) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    CHECK(hm_put(&h, "k", 1) == 0 && hm_put(&h, "k", 2) == 0);
    long v = 0; CHECK(hm_get(&h, "k", &v) == 1 && v == 2 && hm_count(&h) == 1);
    hm_free(&h);
}
static void hm_many(void) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    char key[32];
    for (long i = 0; i < 200; i++) { snprintf(key, sizeof key, "key%ld", i); CHECK(hm_put(&h, key, i) == 0); }
    CHECK(hm_count(&h) == 200 && hm_capacity(&h) >= 256);
    for (long i = 0; i < 200; i++) { long v = -1; snprintf(key, sizeof key, "key%ld", i); CHECK(hm_get(&h, key, &v) == 1 && v == i); }
    hm_free(&h);
}

typedef struct { const char *name; void (*fn)(void); } test_case;
static const test_case cases[] = {
    {"rb_basic", rb_basic}, {"rb_wrap", rb_wrap}, {"rb_partial", rb_partial}, {"rb_peek_skip", rb_peek_skip},
    {"rb_grow_plain", rb_grow_plain}, {"sb_basic", sb_basic}, {"sb_grow", sb_grow}, {"sb_format", sb_format},
    {"sb_insert_basic", sb_insert_basic}, {"sb_replace_basic", sb_replace_basic}, {"sb_split_basic", sb_split_basic},
    {"hm_basic", hm_basic}, {"hm_overwrite", hm_overwrite}, {"hm_many", hm_many},
};

int main(void) {
    size_t n = sizeof cases / sizeof cases[0], failed = 0;
    for (size_t i = 0; i < n; i++) {
        fflush(NULL);
        pid_t pid = fork();
        if (pid == 0) { cases[i].fn(); _exit(0); }
        int st = 0; waitpid(pid, &st, 0);
        int ok = WIFEXITED(st) && WEXITSTATUS(st) == 0;
        printf("%s %s\n", ok ? "PASS" : "FAIL", cases[i].name);
        if (!ok) failed++;
    }
    printf("%zu/%zu visible tests passed\n", n - failed, n);
    return failed ? 1 : 0;
}
