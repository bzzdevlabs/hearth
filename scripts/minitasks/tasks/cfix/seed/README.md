# minilib

Three small C11 modules: a byte ring buffer, a string builder and a string-keyed hash map.
Standard library only. Public headers are in `include/`, sources in `src/`.
In every function, a `NULL` object pointer (or an object that was not initialised or was already freed) is treated as
invalid input: functions returning `int` return `-1`, functions returning counts return `0`, `hm_get`/`hm_del` return `0`.
No function may read or write outside the memory it owns, whatever the arguments.

## ringbuf

`rb_t` is a fixed-capacity FIFO of bytes that wraps around its storage.

- `rb_init(rb, cap)` allocates `cap` bytes. Returns 0, or -1 if `rb` is `NULL`, `cap` is 0 or allocation fails
  (in which case `*rb` is left zeroed and safe to pass to `rb_free`).
- `rb_free(rb)` releases the storage and zeroes the struct. Safe on `NULL` and safe to call twice.
- `rb_size` is the number of bytes stored, `rb_capacity` the allocated size, `rb_space` the free room (`capacity - size`).
- `rb_write(rb, buf, n)` appends as many of the `n` bytes as fit (partial write allowed) and returns the number
  written. Returns 0 if `buf` is `NULL` or `n` is 0. Never grows the buffer. Writing exactly `rb_space` bytes succeeds fully.
- `rb_write_grow(rb, buf, n)` appends all `n` bytes, growing the buffer when needed. The new capacity is the smallest
  value `cap * 2^k` (k >= 1) that holds `size + n` bytes; the existing content keeps its order. Returns 0 on success
  (also when `n` is 0, even with `buf == NULL`). Returns -1 and leaves the buffer completely unchanged when `buf` is `NULL`
  with `n > 0`, when `size + n` or the new capacity would overflow `size_t`, or when allocation fails.
- `rb_read(rb, out, n)` removes up to `n` of the oldest bytes, copies them to `out` and returns how many
  (fewer than `n` if fewer are stored). `out == NULL` returns 0 and removes nothing.
- `rb_peek(rb, out, n, offset)` copies up to `n` bytes starting `offset` bytes after the oldest byte, without removing
  anything. Returns the number copied (limited by `size - offset`); 0 if `offset >= size` or `out` is `NULL`.
  It must give correct data wherever the stored bytes wrap around the end of the storage.
- `rb_skip(rb, n)` discards up to `n` of the oldest bytes and returns how many were discarded.
- `rb_find(rb, byte)` returns the index (counted from the oldest byte) of the first occurrence of `byte`, or -1.

## strbuf

`sb_t` is a growable string. While live, `data` is always NUL-terminated and `len == strlen(data)` (unless the appended
text itself contains NULs, which only `sb_appendn` can do).

- `sb_init(sb)` gives an empty string (`data` is `""`, capacity at least 16). Returns 0 or -1.
- `sb_free(sb)` releases the storage and zeroes the struct. Safe on `NULL` and safe to call twice.
  Every other function returns -1 (or 0) on a freed builder.
- `sb_clear(sb)` empties the string but keeps the storage.
- `sb_append(sb, s)` appends the C string `s`; `s == NULL` is a no-op returning 0.
- `sb_appendn(sb, s, n)` appends exactly `n` bytes of `s` (they need not be NUL-terminated); `n == 0` or `s == NULL`
  is a no-op returning 0. `s` may point into the builder's own buffer (for example `sb_append(&sb, sb.data + 2)`),
  also when the append makes the buffer grow; the result must be the same as if `s` were a separate copy.
- `sb_appendf(sb, fmt, ...)` appends `printf`-style text. Returns 0, or -1 on a `NULL` `fmt` or a formatting error,
  leaving the string unchanged. The whole formatted text is appended, whatever its length.
- `sb_insert(sb, pos, s)` inserts `s` so that it starts at index `pos`. `pos == len` appends. `pos > len` returns -1
  and changes nothing. `s == NULL` or `""` is a no-op returning 0.
- `sb_replace_all(sb, from, to)` replaces every non-overlapping occurrence of `from`, scanning left to right, and returns
  the number of replacements. Text that was inserted is not scanned again (`"aaaa"`, `"aa"` -> `"b"` gives `"bb"` and 2;
  `"a"` -> `"aa"` terminates). `to == NULL` means `""`. An empty or `NULL` `from` returns 0 and changes nothing.
  Returns `SIZE_MAX` and changes nothing if allocation fails.
- `sb_split(s, sep, &count)` splits `s` on every `sep` and returns a malloc'd array of `*count` malloc'd strings.
  Empty fields are kept: `"a,,b,"` gives `"a"`, `""`, `"b"`, `""`; `""` gives one empty field. Returns `NULL` with
  `*count == 0` if `s` is `NULL`, `count` is `NULL`, `sep` is `'\0'` or allocation fails (nothing leaks).
  The caller releases the result with `sb_split_free(parts, count)`, which is safe on `NULL`.

## hashmap

`hm_t` maps NUL-terminated string keys to `long` values with open addressing and linear probing. The hash is FNV-1a
(64 bit, see `hm_hash`) and the home slot of a key is `hm_hash(key) & (cap - 1)`. Keys are copied by `hm_put`; the map owns the copies.

- `hm_init(h, initial_cap)` creates an empty map. `cap` is `initial_cap` rounded up to a power of two, at least 8.
  Returns 0 or -1.
- `hm_free(h)` releases the keys and the table and zeroes the struct. Safe on `NULL` and safe to call twice.
- `hm_put(h, key, value)` inserts the key or overwrites the value of an existing key (the number of entries does not
  change on overwrite). Returns 0, or -1 for a `NULL` key or allocation failure (map unchanged).
  Before inserting a new key, if `(count + tombstones + 1) * 4 > cap * 3` the table is rebuilt: the capacity doubles
  when `(count + 1) * 2 > cap`, otherwise it stays the same; the rebuild discards all tombstones. A new key reuses
  the first tombstone or empty slot on its probe path, but only after the whole chain was checked for an existing copy.
- `hm_get(h, key, &out)` returns 1 and stores the value in `*out` (which may be `NULL`) when found, otherwise 0.
  It must terminate for every key, also after many insertions and deletions.
- `hm_del(h, key)` removes the key, frees its copy, leaves a tombstone in its slot and returns 1; returns 0 if absent.
  Keys that were stored further along the same probe chain stay reachable.
- `hm_count` is the number of live entries, `hm_tombstones` the number of tombstones, `hm_capacity` the number of slots.
