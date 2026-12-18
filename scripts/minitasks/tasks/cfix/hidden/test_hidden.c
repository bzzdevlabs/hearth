/* Hidden tests. Usage: test_hidden <case>   (exit code 0 = pass). Each case runs in its own process. */
#include "hashmap.h"
#include "ringbuf.h"
#include "strbuf.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)
#define TEST(name) static void t_##name(void)

static void fill_ring(rb_t *rb, size_t cap, size_t head, const char *data) { /* leaves head at `head` with data stored */
    char tmp[64] = {0};
    CHECK(rb_init(rb, cap) == 0);
    if (head) { CHECK(rb_write(rb, tmp, head) == head && rb_skip(rb, head) == head); }
    CHECK(rb_write(rb, data, strlen(data)) == strlen(data));
}
static void expect_read(rb_t *rb, const char *want) {
    char out[256] = {0}; size_t n = strlen(want);
    CHECK(rb_size(rb) == n && rb_read(rb, out, sizeof out) == n && memcmp(out, want, n) == 0);
}

/* ---- ringbuf ---- */
TEST(rb_init_invalid) {
    rb_t rb; CHECK(rb_init(&rb, 0) == -1); rb_free(&rb);
    CHECK(rb_init(NULL, 4) == -1); rb_free(NULL);
    CHECK(rb_size(NULL) == 0 && rb_capacity(NULL) == 0 && rb_space(NULL) == 0);
}
TEST(rb_free_twice) {
    rb_t rb; CHECK(rb_init(&rb, 4) == 0); rb_free(&rb); rb_free(&rb);
    CHECK(rb_write(&rb, "a", 1) == 0 && rb_capacity(&rb) == 0);
}
TEST(rb_write_exact_fill_and_refill) {
    rb_t rb; CHECK(rb_init(&rb, 5) == 0);
    CHECK(rb_write(&rb, "12345", 5) == 5 && rb_space(&rb) == 0 && rb_size(&rb) == 5);
    char out[8]; CHECK(rb_read(&rb, out, 2) == 2 && rb_write(&rb, "ab", 2) == 2 && rb_space(&rb) == 0);
    expect_read(&rb, "345ab"); rb_free(&rb);
}
TEST(rb_partial_write_wrapped) {
    rb_t rb; fill_ring(&rb, 6, 4, "xy");           /* head 4, len 2: free area wraps */
    CHECK(rb_write(&rb, "ABCDEFG", 7) == 4 && rb_size(&rb) == 6); expect_read(&rb, "xyABCD"); rb_free(&rb);
}
TEST(rb_peek_wrapped_offset) {
    rb_t rb; fill_ring(&rb, 8, 6, "67abcdef");     /* stored bytes wrap around the end */
    char out[16] = {0};
    CHECK(rb_peek(&rb, out, 4, 3) == 4 && memcmp(out, "bcde", 4) == 0);
    CHECK(rb_peek(&rb, out, 6, 2) == 6 && memcmp(out, "abcdef", 6) == 0);
    CHECK(rb_peek(&rb, out, 3, 7) == 1 && out[0] == 'f');
    rb_free(&rb);
}
TEST(rb_peek_offset_head_after_wrap) {
    rb_t rb; fill_ring(&rb, 8, 2, "ABCDEFGH");     /* head 2, full: wraps at index 6 */
    char out[16] = {0};
    CHECK(rb_peek(&rb, out, 8, 0) == 8 && memcmp(out, "ABCDEFGH", 8) == 0);
    CHECK(rb_peek(&rb, out, 4, 4) == 4 && memcmp(out, "EFGH", 4) == 0);
    rb_free(&rb);
}
TEST(rb_peek_limits) {
    rb_t rb; fill_ring(&rb, 8, 0, "abcde"); char out[16] = {0};
    CHECK(rb_peek(&rb, out, 100, 2) == 3 && memcmp(out, "cde", 3) == 0);
    CHECK(rb_peek(&rb, out, 1, 5) == 0 && rb_peek(&rb, out, 1, SIZE_MAX) == 0 && rb_peek(&rb, NULL, 1, 0) == 0);
    CHECK(rb_size(&rb) == 5); expect_read(&rb, "abcde"); rb_free(&rb);
}
TEST(rb_skip_more_than_stored) {
    rb_t rb; fill_ring(&rb, 8, 5, "abcd");
    CHECK(rb_skip(&rb, 1) == 1 && rb_skip(&rb, 100) == 3 && rb_size(&rb) == 0 && rb_skip(&rb, 1) == 0);
    CHECK(rb_write(&rb, "zz", 2) == 2); expect_read(&rb, "zz"); rb_free(&rb);
}
TEST(rb_find_wrapped) {
    rb_t rb; fill_ring(&rb, 8, 6, "ab#cd#");
    CHECK(rb_find(&rb, '#') == 2 && rb_find(&rb, 'd') == 4 && rb_find(&rb, 'q') == -1 && rb_find(NULL, 'a') == -1);
    rb_free(&rb);
}
TEST(rb_grow_capacity_doubles) {
    rb_t rb; fill_ring(&rb, 4, 0, "abcd");
    CHECK(rb_write_grow(&rb, "efgh", 4) == 0 && rb_capacity(&rb) == 8);
    CHECK(rb_write_grow(&rb, "i", 1) == 0 && rb_capacity(&rb) == 16 && rb_size(&rb) == 9);
    expect_read(&rb, "abcdefghi"); rb_free(&rb);
}
TEST(rb_grow_large_write) {
    rb_t rb; CHECK(rb_init(&rb, 4) == 0);
    char big[20]; for (int i = 0; i < 20; i++) big[i] = (char)('a' + i);
    CHECK(rb_write_grow(&rb, big, 20) == 0 && rb_capacity(&rb) == 32 && rb_size(&rb) == 20);
    char out[32]; CHECK(rb_read(&rb, out, 32) == 20 && memcmp(out, big, 20) == 0); rb_free(&rb);
}
TEST(rb_grow_when_wrapped) {
    rb_t rb; fill_ring(&rb, 8, 6, "ABCDEF");       /* wrapped content */
    CHECK(rb_write_grow(&rb, "ghijkl", 6) == 0 && rb_capacity(&rb) == 16);
    expect_read(&rb, "ABCDEFghijkl"); rb_free(&rb);
}
TEST(rb_grow_overflow_rejected) {
    rb_t rb; fill_ring(&rb, 8, 0, "x"); char buf[16] = {0};
    CHECK(rb_write_grow(&rb, buf, SIZE_MAX) == -1 && rb_size(&rb) == 1 && rb_capacity(&rb) == 8);
    CHECK(rb_write_grow(&rb, buf, SIZE_MAX - 1) == -1 && rb_size(&rb) == 1);
    expect_read(&rb, "x"); rb_free(&rb);
}
TEST(rb_grow_null_and_zero) {
    rb_t rb; fill_ring(&rb, 4, 0, "ab");
    CHECK(rb_write_grow(&rb, NULL, 3) == -1 && rb_size(&rb) == 2 && rb_capacity(&rb) == 4);
    CHECK(rb_write_grow(&rb, NULL, 0) == 0 && rb_write_grow(&rb, "z", 0) == 0 && rb_capacity(&rb) == 4);
    CHECK(rb_write_grow(NULL, "a", 1) == -1); rb_free(&rb);
}
TEST(rb_stream_with_growth) {
    rb_t rb; CHECK(rb_init(&rb, 3) == 0);
    char model[4096]; size_t mlen = 0, mhead = 0; unsigned seed = 12345;
    for (int step = 0; step < 300; step++) {
        seed = seed * 1103515245u + 12345u;
        size_t n = (seed >> 16) % 9 + 1; char chunk[16];
        for (size_t i = 0; i < n; i++) chunk[i] = (char)('A' + (seed >> (i + 3)) % 26);
        if (step % 3 != 2) {
            CHECK(rb_write_grow(&rb, chunk, n) == 0); memcpy(model + mlen, chunk, n); mlen += n;
        } else {
            char out[16]; size_t want = n < mlen - mhead ? n : mlen - mhead;
            CHECK(rb_read(&rb, out, n) == want && memcmp(out, model + mhead, want) == 0); mhead += want;
        }
        CHECK(rb_size(&rb) == mlen - mhead);
    }
    rb_free(&rb);
}

/* ---- strbuf ---- */
TEST(sb_free_twice_and_use_after) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "x") == 0); sb_free(&sb); sb_free(&sb); sb_free(NULL);
    CHECK(sb_append(&sb, "y") == -1 && sb_appendf(&sb, "%d", 1) == -1 && sb_insert(&sb, 0, "a") == -1);
    CHECK(sb_replace_all(&sb, "a", "b") == 0);
}
TEST(sb_append_null_noop) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "ab") == 0);
    CHECK(sb_append(&sb, NULL) == 0 && sb_appendn(&sb, NULL, 4) == 0 && sb_appendn(&sb, "zz", 0) == 0);
    CHECK(strcmp(sb.data, "ab") == 0 && sb.len == 2); sb_free(&sb);
}
TEST(sb_append_exact_capacity) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    CHECK(sb_append(&sb, "0123456789abcde") == 0 && sb.len == 15 && strlen(sb.data) == 15);
    CHECK(sb_append(&sb, "f") == 0 && sb.len == 16 && strcmp(sb.data, "0123456789abcdef") == 0); sb_free(&sb);
}
TEST(sb_appendn_partial_and_nul) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    CHECK(sb_appendn(&sb, "hello world", 5) == 0 && strcmp(sb.data, "hello") == 0);
    CHECK(sb_appendn(&sb, "a\0b", 3) == 0 && sb.len == 8 && sb.data[7] == 'b' && sb.data[8] == '\0'); sb_free(&sb);
}
TEST(sb_self_append_no_growth) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "abc") == 0);
    CHECK(sb_append(&sb, sb.data) == 0 && strcmp(sb.data, "abcabc") == 0 && sb.len == 6); sb_free(&sb);
}
TEST(sb_self_append_with_growth) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "abcdefghijklmno") == 0);
    CHECK(sb_append(&sb, sb.data + 3) == 0 && strcmp(sb.data, "abcdefghijklmnodefghijklmno") == 0);
    CHECK(sb_appendn(&sb, sb.data, 40 > sb.len ? sb.len : 40) == 0 && sb.len == 54); sb_free(&sb);
}
TEST(sb_appendf_basic_and_multi) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    CHECK(sb_appendf(&sb, "x=%d", 5) == 0 && sb_appendf(&sb, " y=%s", "ok") == 0 && sb_appendf(&sb, "%c%c", 'a', 'b') == 0);
    CHECK(strcmp(sb.data, "x=5 y=ok" "ab") == 0 && sb.len == 10); sb_free(&sb);
}
TEST(sb_appendf_long_output) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, ">") == 0);
    CHECK(sb_appendf(&sb, "%0300d|%s", 7, "end") == 0 && sb.len == 305 && strlen(sb.data) == 305);
    CHECK(sb.data[299] == '0' && sb.data[300] == '7' && strcmp(sb.data + 302, "end") == 0); sb_free(&sb);
}
TEST(sb_appendf_edge_inputs) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "k") == 0);
    CHECK(sb_appendf(&sb, "%s", "") == 0 && sb_appendf(&sb, "") == 0 && strcmp(sb.data, "k") == 0 && sb.len == 1);
    CHECK(sb_appendf(&sb, NULL) == -1 && sb_appendf(NULL, "x") == -1 && strcmp(sb.data, "k") == 0); sb_free(&sb);
}
TEST(sb_insert_keeps_terminator) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "hello world") == 0);
    sb_clear(&sb); CHECK(sb_append(&sb, "abc") == 0);  /* stale bytes remain after the NUL */
    CHECK(sb_insert(&sb, 1, "XY") == 0 && strcmp(sb.data, "aXYbc") == 0 && sb.len == 5); sb_free(&sb);
}
TEST(sb_insert_positions) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "bd") == 0);
    CHECK(sb_insert(&sb, 0, "a") == 0 && sb_insert(&sb, 2, "c") == 0 && sb_insert(&sb, sb.len, "e") == 0);
    CHECK(strcmp(sb.data, "abcde") == 0 && sb.len == 5); sb_free(&sb);
}
TEST(sb_insert_invalid) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "abc") == 0);
    CHECK(sb_insert(&sb, 4, "x") == -1 && sb_insert(&sb, SIZE_MAX, "x") == -1 && strcmp(sb.data, "abc") == 0);
    CHECK(sb_insert(&sb, 1, NULL) == 0 && sb_insert(&sb, 1, "") == 0 && strcmp(sb.data, "abc") == 0); sb_free(&sb);
}
TEST(sb_insert_with_growth) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "0123456789abcde") == 0);
    CHECK(sb_insert(&sb, 3, "<<<<<<<<<<<<<<<<<<<<>") == 0 && sb.len == 36 && strlen(sb.data) == 36);
    CHECK(strncmp(sb.data, "012<<<", 6) == 0 && strcmp(sb.data + 24, "3456789abcde") == 0); sb_free(&sb);
}
TEST(sb_replace_empty_needle) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "abc") == 0);
    CHECK(sb_replace_all(&sb, "", "X") == 0 && strcmp(sb.data, "abc") == 0 && sb.len == 3);
    CHECK(sb_replace_all(&sb, NULL, "X") == 0 && strcmp(sb.data, "abc") == 0); sb_free(&sb);
}
TEST(sb_replace_overlapping_matches) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "aaaa") == 0);
    CHECK(sb_replace_all(&sb, "aa", "b") == 2 && strcmp(sb.data, "bb") == 0 && sb.len == 2);
    sb_clear(&sb); CHECK(sb_append(&sb, "aaa") == 0);
    CHECK(sb_replace_all(&sb, "aa", "xyz") == 1 && strcmp(sb.data, "xyza") == 0); sb_free(&sb);
}
TEST(sb_replace_growing_and_not_rescanned) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "aXa") == 0);
    CHECK(sb_replace_all(&sb, "a", "aa") == 2 && strcmp(sb.data, "aaXaa") == 0 && sb.len == 5);
    CHECK(sb_replace_all(&sb, "aa", "a") == 2 && strcmp(sb.data, "aXa") == 0);
    CHECK(sb_append(&sb, "tail") == 0 && strcmp(sb.data, "aXatail") == 0); sb_free(&sb);
}
TEST(sb_replace_delete_and_none) {
    sb_t sb; CHECK(sb_init(&sb) == 0 && sb_append(&sb, "a-b-c") == 0);
    CHECK(sb_replace_all(&sb, "x", "y") == 0 && strcmp(sb.data, "a-b-c") == 0);
    CHECK(sb_replace_all(&sb, "-", NULL) == 2 && strcmp(sb.data, "abc") == 0 && sb.len == 3);
    CHECK(sb_replace_all(&sb, "abc", "") == 1 && sb.len == 0 && sb.data[0] == '\0'); sb_free(&sb);
}
TEST(sb_split_edges) {
    size_t n = 99; char **p = sb_split("", ',', &n);
    CHECK(p && n == 1 && strcmp(p[0], "") == 0); sb_split_free(p, n);
    p = sb_split(",a,", ',', &n); CHECK(p && n == 3 && !*p[0] && strcmp(p[1], "a") == 0 && !*p[2]); sb_split_free(p, n);
    p = sb_split(",", ',', &n); CHECK(p && n == 2 && !*p[0] && !*p[1]); sb_split_free(p, n);
}
TEST(sb_split_regular) {
    size_t n = 0; char **p = sb_split("one two  three", ' ', &n);
    CHECK(p && n == 4 && strcmp(p[0], "one") == 0 && strcmp(p[2], "") == 0 && strcmp(p[3], "three") == 0);
    sb_split_free(p, n);
    p = sb_split("nosep", ',', &n); CHECK(p && n == 1 && strcmp(p[0], "nosep") == 0); sb_split_free(p, n);
}
TEST(sb_split_invalid) {
    size_t n = 7;
    CHECK(sb_split(NULL, ',', &n) == NULL && n == 0);
    n = 7; CHECK(sb_split("a,b", '\0', &n) == NULL && n == 0);
    CHECK(sb_split("a,b", ',', NULL) == NULL); sb_split_free(NULL, 0);
}
TEST(sb_scenario_report) {
    sb_t sb; CHECK(sb_init(&sb) == 0);
    for (int i = 0; i < 20; i++) CHECK(sb_appendf(&sb, "item%02d;", i) == 0);
    CHECK(sb.len == 140 && strlen(sb.data) == 140);
    CHECK(sb_replace_all(&sb, ";", "; ") == 20 && sb.len == 160);
    CHECK(sb_insert(&sb, 0, "[") == 0 && sb_append(&sb, "]") == 0 && sb.data[0] == '[' && sb.data[sb.len - 1] == ']' && strlen(sb.data) == 162);
    size_t n; char **p = sb_split(sb.data, ' ', &n); CHECK(p && n == 21 && strcmp(p[0], "[item00;") == 0 && strcmp(p[20], "]") == 0);
    sb_split_free(p, n); sb_free(&sb);
}

/* ---- hashmap ---- */
/* Fills keys[0..n) with distinct keys whose home slot in a table of `cap` slots is `slot`. */
static void collide(char keys[][24], int n, size_t cap, size_t slot) {
    int found = 0;
    for (long i = 0; found < n; i++) {
        char k[24]; snprintf(k, sizeof k, "c%ld", i);
        if ((hm_hash(k) & (cap - 1)) == slot) strcpy(keys[found++], k);
    }
}
TEST(hm_init_rounding) {
    hm_t h; CHECK(hm_init(&h, 0) == 0 && hm_capacity(&h) == 8); hm_free(&h);
    CHECK(hm_init(&h, 9) == 0 && hm_capacity(&h) == 16); hm_free(&h);
    CHECK(hm_init(&h, 100) == 0 && hm_capacity(&h) == 128 && hm_count(&h) == 0); hm_free(&h);
    CHECK(hm_init(NULL, 8) == -1 && hm_capacity(NULL) == 0 && hm_count(NULL) == 0 && hm_tombstones(NULL) == 0);
}
TEST(hm_free_twice) {
    hm_t h; CHECK(hm_init(&h, 8) == 0 && hm_put(&h, "a", 1) == 0); hm_free(&h); hm_free(&h); hm_free(NULL);
    CHECK(hm_put(&h, "b", 1) == -1 && hm_get(&h, "a", NULL) == 0 && hm_del(&h, "a") == 0);
}
TEST(hm_null_arguments) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    long v = 5; CHECK(hm_put(&h, NULL, 1) == -1 && hm_get(&h, NULL, &v) == 0 && hm_del(&h, NULL) == 0 && hm_count(&h) == 0);
    CHECK(hm_put(NULL, "a", 1) == -1 && hm_get(NULL, "a", &v) == 0 && v == 5); hm_free(&h);
}
TEST(hm_key_is_copied) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    char key[8] = "name"; CHECK(hm_put(&h, key, 9) == 0); strcpy(key, "other");
    long v = 0; CHECK(hm_get(&h, "name", &v) == 1 && v == 9 && hm_get(&h, "other", NULL) == 0); hm_free(&h);
}
TEST(hm_overwrite_keeps_count) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    char key[8];
    for (int round = 0; round < 4; round++)
        for (int i = 0; i < 5; i++) { snprintf(key, sizeof key, "k%d", i); CHECK(hm_put(&h, key, round * 10 + i) == 0); }
    CHECK(hm_count(&h) == 5 && hm_capacity(&h) == 8 && hm_tombstones(&h) == 0);
    long v = 0; CHECK(hm_get(&h, "k3", &v) == 1 && v == 33); hm_free(&h);
}
TEST(hm_del_leaves_tombstone) {
    hm_t h; CHECK(hm_init(&h, 8) == 0 && hm_put(&h, "a", 1) == 0 && hm_put(&h, "b", 2) == 0);
    CHECK(hm_del(&h, "a") == 1 && hm_count(&h) == 1 && hm_tombstones(&h) == 1 && hm_del(&h, "a") == 0 && hm_tombstones(&h) == 1);
    CHECK(hm_get(&h, "b", NULL) == 1); hm_free(&h);
}
TEST(hm_del_keeps_chain_reachable) {
    char k[4][24]; collide(k, 4, 8, 3);
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    for (int i = 0; i < 4; i++) CHECK(hm_put(&h, k[i], i + 1) == 0);
    CHECK(hm_del(&h, k[1]) == 1);
    long v = 0; CHECK(hm_get(&h, k[2], &v) == 1 && v == 3 && hm_get(&h, k[3], &v) == 1 && v == 4 && hm_get(&h, k[0], &v) == 1 && v == 1);
    CHECK(hm_get(&h, k[1], NULL) == 0); hm_free(&h);
}
TEST(hm_put_reuses_tombstone) {
    char k[4][24]; collide(k, 4, 8, 5);
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    for (int i = 0; i < 3; i++) CHECK(hm_put(&h, k[i], i) == 0);
    CHECK(hm_del(&h, k[1]) == 1 && hm_tombstones(&h) == 1);
    CHECK(hm_put(&h, k[3], 33) == 0 && hm_tombstones(&h) == 0 && hm_count(&h) == 3);
    long v = 0; CHECK(hm_get(&h, k[2], &v) == 1 && v == 2 && hm_get(&h, k[3], &v) == 1 && v == 33); hm_free(&h);
}
TEST(hm_put_existing_behind_tombstone) {
    char k[3][24]; collide(k, 3, 8, 0);
    hm_t h; CHECK(hm_init(&h, 8) == 0 && hm_put(&h, k[0], 1) == 0 && hm_put(&h, k[1], 2) == 0 && hm_put(&h, k[2], 3) == 0);
    CHECK(hm_del(&h, k[0]) == 1 && hm_put(&h, k[2], 30) == 0 && hm_count(&h) == 2);
    long v = 0; CHECK(hm_get(&h, k[2], &v) == 1 && v == 30 && hm_del(&h, k[2]) == 1 && hm_get(&h, k[2], NULL) == 0);
    CHECK(hm_count(&h) == 1 && hm_get(&h, k[1], &v) == 1 && v == 2); hm_free(&h);
}
TEST(hm_churn_lookup_terminates) {
    hm_t h; CHECK(hm_init(&h, 8) == 0); char key[16];
    for (long i = 0; i < 200; i++) {
        snprintf(key, sizeof key, "tmp%ld", i);
        CHECK(hm_put(&h, key, i) == 0 && hm_del(&h, key) == 1);
    }
    CHECK(hm_get(&h, "missing", NULL) == 0 && hm_count(&h) == 0 && hm_tombstones(&h) < hm_capacity(&h)); hm_free(&h);
}
TEST(hm_load_invariant_under_churn) {
    hm_t h; CHECK(hm_init(&h, 8) == 0); char key[16];
    for (long i = 0; i < 150; i++) {
        snprintf(key, sizeof key, "n%ld", i); CHECK(hm_put(&h, key, i) == 0);
        if (i >= 3) { snprintf(key, sizeof key, "n%ld", i - 3); CHECK(hm_del(&h, key) == 1); }
        CHECK((hm_count(&h) + hm_tombstones(&h)) * 4 <= hm_capacity(&h) * 3);
    }
    CHECK(hm_count(&h) == 3 && hm_capacity(&h) == 8); hm_free(&h);
}
TEST(hm_rehash_clears_tombstones) {
    char k[6][24]; collide(k, 6, 8, 1);
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    for (int i = 0; i < 5; i++) CHECK(hm_put(&h, k[i], i) == 0);
    CHECK(hm_del(&h, k[0]) == 1 && hm_del(&h, k[1]) == 1 && hm_del(&h, k[2]) == 1 && hm_tombstones(&h) == 3);
    CHECK(hm_put(&h, "zz-new", 1) == 0 && hm_put(&h, "yy-new", 2) == 0);  /* load limit reached: rebuild in place */
    CHECK(hm_capacity(&h) == 8 && hm_tombstones(&h) < 3);
    long v = 0; CHECK(hm_get(&h, k[3], &v) == 1 && v == 3 && hm_get(&h, k[4], &v) == 1 && v == 4);
    CHECK(hm_get(&h, "zz-new", &v) == 1 && v == 1 && hm_get(&h, "yy-new", &v) == 1 && v == 2); hm_free(&h);
}
TEST(hm_growth_keeps_entries) {
    hm_t h; CHECK(hm_init(&h, 8) == 0); char key[16];
    for (long i = 0; i < 1000; i++) { snprintf(key, sizeof key, "g%ld", i); CHECK(hm_put(&h, key, i * 2) == 0); }
    CHECK(hm_count(&h) == 1000 && hm_capacity(&h) >= 1024 && (hm_capacity(&h) & (hm_capacity(&h) - 1)) == 0);
    for (long i = 1; i < 1000; i += 2) { snprintf(key, sizeof key, "g%ld", i); CHECK(hm_del(&h, key) == 1); }
    for (long i = 0; i < 1000; i++) {
        long v = -1; snprintf(key, sizeof key, "g%ld", i);
        CHECK(hm_get(&h, key, &v) == (i % 2 == 0) && (i % 2 || v == i * 2));
    }
    CHECK(hm_count(&h) == 500); hm_free(&h);
}
TEST(hm_model_stress) {
    hm_t h; CHECK(hm_init(&h, 8) == 0);
    long model[64]; int live[64] = {0}; unsigned seed = 99; char key[16];
    for (int step = 0; step < 3000; step++) {
        seed = seed * 1664525u + 1013904223u; int id = (int)((seed >> 16) % 64); int op = (int)((seed >> 8) % 3);
        snprintf(key, sizeof key, "s%d", id);
        if (op == 0) { CHECK(hm_put(&h, key, step) == 0); model[id] = step; live[id] = 1; }
        else if (op == 1) { CHECK(hm_del(&h, key) == live[id]); live[id] = 0; }
        else { long v = -1; CHECK(hm_get(&h, key, &v) == live[id] && (!live[id] || v == model[id])); }
    }
    size_t cnt = 0; for (int i = 0; i < 64; i++) cnt += (size_t)live[i];
    CHECK(hm_count(&h) == cnt); hm_free(&h);
}

typedef struct { const char *name; void (*fn)(void); } test_case;
#define X(name) {#name, t_##name},
static const test_case cases[] = {
X(rb_init_invalid) X(rb_free_twice) X(rb_write_exact_fill_and_refill) 
X(rb_partial_write_wrapped) X(rb_peek_wrapped_offset) X(rb_peek_offset_head_after_wrap)
X(rb_peek_limits) X(rb_skip_more_than_stored) X(rb_find_wrapped) X(rb_grow_capacity_doubles) X(rb_grow_large_write)
X(rb_grow_when_wrapped) X(rb_grow_overflow_rejected) X(rb_grow_null_and_zero)
X(rb_stream_with_growth)
X(sb_free_twice_and_use_after) X(sb_append_null_noop) X(sb_append_exact_capacity) 
X(sb_appendn_partial_and_nul) X(sb_self_append_no_growth) X(sb_self_append_with_growth)
X(sb_appendf_basic_and_multi) X(sb_appendf_long_output) X(sb_appendf_edge_inputs) X(sb_insert_keeps_terminator)
X(sb_insert_positions) X(sb_insert_invalid) X(sb_insert_with_growth)
X(sb_replace_empty_needle) X(sb_replace_overlapping_matches) X(sb_replace_growing_and_not_rescanned)
X(sb_replace_delete_and_none) X(sb_split_edges) X(sb_split_regular) X(sb_split_invalid) X(sb_scenario_report)
X(hm_init_rounding) X(hm_free_twice) X(hm_null_arguments) X(hm_key_is_copied)
X(hm_overwrite_keeps_count) X(hm_del_leaves_tombstone) X(hm_del_keeps_chain_reachable)
X(hm_put_reuses_tombstone) X(hm_put_existing_behind_tombstone) X(hm_churn_lookup_terminates)
X(hm_load_invariant_under_churn) X(hm_rehash_clears_tombstones) X(hm_growth_keeps_entries) X(hm_model_stress)
};

int main(int argc, char **argv) {
    size_t n = sizeof cases / sizeof cases[0];
    if (argc < 2) { fprintf(stderr, "usage: %s <case>|--list\n", argv[0]); return 2; }
    for (size_t i = 0; i < n; i++) {
        if (strcmp(argv[1], "--list") == 0) puts(cases[i].name);
        else if (strcmp(argv[1], cases[i].name) == 0) { cases[i].fn(); return 0; }
    }
    return strcmp(argv[1], "--list") == 0 ? 0 : 2;
}
