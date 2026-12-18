#ifndef STRBUF_H
#define STRBUF_H
#include <stddef.h>

typedef struct {
    char *data;   /* always NUL-terminated while the builder is live */
    size_t len;   /* characters, not counting the NUL */
    size_t cap;   /* allocated bytes */
} sb_t;

int sb_init(sb_t *sb);
void sb_free(sb_t *sb);
void sb_clear(sb_t *sb);
int sb_append(sb_t *sb, const char *s);
int sb_appendn(sb_t *sb, const char *s, size_t n);
int sb_appendf(sb_t *sb, const char *fmt, ...);
int sb_insert(sb_t *sb, size_t pos, const char *s);
size_t sb_replace_all(sb_t *sb, const char *from, const char *to);
char **sb_split(const char *s, char sep, size_t *count);
void sb_split_free(char **parts, size_t count);

#endif
