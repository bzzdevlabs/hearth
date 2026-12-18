// Package kv is an in-memory key-value store; see README.md for the specification.
package kv

import "time"

// Reason says why an entry left the store.
type Reason int

const (
	Capacity Reason = iota + 1
	Expired
	Deleted
)

// String returns "capacity", "expired", "deleted" or "unknown".
func (r Reason) String() string {
	panic("not implemented")
}

// Stats holds the counters of a store.
type Stats struct{ Hits, Misses, Evictions, Expirations uint64 }

// Options configures a store.
type Options struct {
	Capacity   int
	DefaultTTL time.Duration
	Now        func() time.Time
	OnEvict    func(key string, value any, r Reason)
}

// Store is a concurrency-safe LRU store with optional TTLs.
type Store struct {
	// TODO: add fields
}

// New creates a store. It panics if opts.Capacity <= 0.
func New(opts Options) *Store {
	panic("not implemented")
}

// Get returns the live value of key and marks it as used.
func (s *Store) Get(key string) (any, bool) {
	panic("not implemented")
}

// Set stores value under key with the default TTL.
func (s *Store) Set(key string, value any) {
	panic("not implemented")
}

// SetTTL stores value under key with the given TTL (ttl <= 0 means no expiry).
func (s *Store) SetTTL(key string, value any, ttl time.Duration) {
	panic("not implemented")
}

// Delete removes key and reports whether a live entry was removed.
func (s *Store) Delete(key string) bool {
	panic("not implemented")
}

// Len returns the number of live entries.
func (s *Store) Len() int {
	panic("not implemented")
}

// Keys returns the live keys, most recently used first.
func (s *Store) Keys() []string {
	panic("not implemented")
}

// CompareAndSwap replaces the value of key by new if it currently equals old.
func (s *Store) CompareAndSwap(key string, old, new any) bool {
	panic("not implemented")
}

// Stats returns a snapshot of the counters.
func (s *Store) Stats() Stats {
	panic("not implemented")
}
