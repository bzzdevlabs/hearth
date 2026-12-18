# kv

Package `kv` (module `kv`) is an in-memory key-value store with string keys and `any` values. It is safe for
concurrent use, has a fixed capacity with least-recently-used (LRU) eviction, optional per-entry time-to-live (TTL)
driven by an injectable clock, an eviction callback and counters.

```go
type Reason int
const (
    Capacity Reason = iota + 1 // removed to make room for a new key
    Expired                    // removed because its TTL had elapsed
    Deleted                    // removed by Delete
)
func (r Reason) String() string // "capacity", "expired", "deleted"; any other value: "unknown"

type Stats struct{ Hits, Misses, Evictions, Expirations uint64 }

type Options struct {
    Capacity   int                                   // maximum number of entries
    DefaultTTL time.Duration                         // TTL used by Set
    Now        func() time.Time                      // clock; nil means time.Now
    OnEvict    func(key string, value any, r Reason) // may be nil
}

func New(opts Options) *Store
func (s *Store) Get(key string) (any, bool)
func (s *Store) Set(key string, value any)
func (s *Store) SetTTL(key string, value any, ttl time.Duration)
func (s *Store) Delete(key string) bool
func (s *Store) Len() int
func (s *Store) Keys() []string
func (s *Store) CompareAndSwap(key string, old, new any) bool
func (s *Store) Stats() Stats
```

A `Store` is only valid when created by `New`; its zero value is not supported.

## Rules

Terms: an entry is *live* or *expired*; "the front" is the most recently used end of the LRU order and "the back"
the least recently used end. Entries are always kept in LRU order, even the expired ones that are still stored.

### Construction

1. `New` panics if `Capacity <= 0`. A `nil` `Now` means `time.Now`; a `nil` `OnEvict` means no callback.
2. A `DefaultTTL <= 0` means entries stored by `Set` never expire.

### Time and expiry

3. The clock is read exactly once at the start of each `Get`, `Set`, `SetTTL`, `Delete`, `Len`, `Keys` and
   `CompareAndSwap` call (the value read is used for that whole call), and never by `Stats`. `New` does not read it.
   The clock never calls the store.
4. `Set(k, v)` is `SetTTL(k, v, DefaultTTL)`. In `SetTTL`, a `ttl > 0` makes the entry expire at `now + ttl`; a
   `ttl <= 0` makes the entry never expire (even if `DefaultTTL > 0`).
5. An entry with an expiry time `t` is expired when `now >= t` (at exactly `t` it is already expired).
6. Expired entries are removed lazily, and only in these situations:
   - an operation on that exact key finds it expired (`Get`, `Set`, `SetTTL`, `Delete`, `CompareAndSwap`);
   - `Len` and `Keys` remove all expired entries before they answer;
   - a `Set`/`SetTTL` of a new key when the store is full (rule 11).

   `Stats` removes nothing. Every removal of an expired entry counts one `Expirations` and calls `OnEvict` with
   reason `Expired`. Until it is removed, an expired entry keeps its place in the LRU order and counts toward the
   capacity.

### Operations

7. `Get(k)`: if `k` is stored and live it is a hit: `Hits++`, the entry moves to the front, and `(value, true)` is
   returned. Otherwise it is a miss: `Misses++`, `(nil, false)` is returned, the order of the other entries is not
   changed, and if `k` was stored but expired it is first removed (rule 6).
8. `Set`/`SetTTL` of a key that is stored and live: the value is replaced, the expiry is recomputed by rule 4 from
   the current time (so the TTL is reset, or removed if the new TTL is `<= 0`, and an old TTL is never kept), the
   entry moves to the front, nothing is evicted and `OnEvict` is not called (a replaced value is not reported).
9. `Set`/`SetTTL` of a key that is stored but expired: that entry is removed first as in rule 6 (`Expired`
   callback, `Expirations++`), then the key is inserted as a new entry (rule 10). Since one entry was just removed
   the store is not full, so no other entry is touched.
10. `Set`/`SetTTL` of a new key inserts it at the front.
11. If the new key arrives while the store holds `Capacity` entries (expired ones included), room is made like this:
    first every expired entry is removed, from the back to the front (each with reason `Expired`); then, if the store
    still holds `Capacity` entries, the entry at the back is removed with reason `Capacity` and `Evictions++`. If the
    store is not full nothing is removed, even if some entries are expired.
12. `Delete(k)`: if `k` is stored and live it is removed, `OnEvict` is called with `Deleted` and `true` is returned.
    `Delete` never changes `Hits`, `Misses`, `Evictions` or `Expirations`, except when `k` is stored but expired: it
    is then removed by rule 6 (reason `Expired`, `Expirations++`, not `Deleted`) and `Delete` returns `false`. A
    missing key returns `false` with no effect.
13. `Len` removes all expired entries (rule 6, from the back to the front) and returns the number of entries left.
    `Keys` does the same and returns the keys of the remaining entries, most recently used first, in a new slice
    the caller may modify freely. Neither changes the LRU order or any counter other than `Expirations`.
14. `CompareAndSwap(k, old, new)`: if `k` is missing, or stored but expired (it is then removed by rule 6), it
    returns `false`. Otherwise the stored value is compared to `old` with Go's `==` on `any` values (so `nil` equals
    `nil`, and `1` (int) is not equal to `int64(1)`; if both are of the same non-comparable dynamic type, such as
    slices, `==` panics: the panic propagates to the caller and the store must stay usable). If they are not equal it
    returns `false` and changes nothing, not even the order. If equal, the value becomes `new`, the entry moves to
    the front (a successful swap counts as a use), its expiry time is left unchanged (the TTL is not reset), and
    `true` is returned. `CompareAndSwap` never changes `Hits` or `Misses`, and never calls `OnEvict` for the replaced
    value.

### Callbacks and counters

15. `OnEvict(key, value, reason)` receives the key and the value stored at the moment of removal. It is called
    synchronously, on the goroutine that made the call, after the store's internal lock has been released and
    before the public method returns, so a callback may call any method of the same store without deadlock. When one
    call removes several entries, the callbacks are made in the order of removal (for example expired entries
    first, then the `Capacity` one). Callbacks of concurrent calls on different goroutines may interleave.
16. The counters are updated at the moment of removal, under the lock, so a callback that calls `Stats` already
    sees the removal that it is reporting. `Evictions` counts only `Capacity` removals; `Expirations` only `Expired`
    ones. `Stats` returns a snapshot, changes nothing and calls no callback.
