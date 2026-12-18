// Package kv is an in-memory key-value store; see README.md for the specification.
package kv

import (
	"container/list"
	"sync"
	"time"
)

// Reason says why an entry left the store.
type Reason int

const (
	Capacity Reason = iota + 1
	Expired
	Deleted
)

// String returns "capacity", "expired", "deleted" or "unknown".
func (r Reason) String() string {
	switch r {
	case Capacity:
		return "capacity"
	case Expired:
		return "expired"
	case Deleted:
		return "deleted"
	}
	return "unknown"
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

type entry struct {
	key     string
	value   any
	expires bool
	expiry  time.Time
}

func (e *entry) expiredAt(now time.Time) bool {
	return e.expires && !now.Before(e.expiry)
}

type event struct {
	key    string
	value  any
	reason Reason
}

// Store is a concurrency-safe LRU store with optional TTLs.
type Store struct {
	mu      sync.Mutex
	cap     int
	ttl     time.Duration
	now     func() time.Time
	onEvict func(key string, value any, r Reason)
	order   *list.List // front = most recently used
	items   map[string]*list.Element
	stats   Stats
	pending []event
}

// New creates a store. It panics if opts.Capacity <= 0.
func New(opts Options) *Store {
	if opts.Capacity <= 0 {
		panic("kv: capacity must be positive")
	}
	now := opts.Now
	if now == nil {
		now = time.Now
	}
	return &Store{
		cap:     opts.Capacity,
		ttl:     opts.DefaultTTL,
		now:     now,
		onEvict: opts.OnEvict,
		order:   list.New(),
		items:   make(map[string]*list.Element),
	}
}

// begin takes the lock and reads the clock; end must be deferred right after.
func (s *Store) begin() time.Time {
	s.mu.Lock()
	return s.now()
}

// end releases the lock, then reports the pending removals to the callback.
func (s *Store) end() {
	events := s.pending
	s.pending = nil
	s.mu.Unlock()
	if s.onEvict == nil {
		return
	}
	for _, ev := range events {
		s.onEvict(ev.key, ev.value, ev.reason)
	}
}

// remove drops an element; the caller holds the lock.
func (s *Store) remove(el *list.Element, r Reason) {
	e := s.order.Remove(el).(*entry)
	delete(s.items, e.key)
	switch r {
	case Capacity:
		s.stats.Evictions++
	case Expired:
		s.stats.Expirations++
	}
	s.pending = append(s.pending, event{e.key, e.value, r})
}

// live returns the live element of key; an expired one is removed first.
func (s *Store) live(key string, now time.Time) *list.Element {
	el, ok := s.items[key]
	if !ok {
		return nil
	}
	if el.Value.(*entry).expiredAt(now) {
		s.remove(el, Expired)
		return nil
	}
	return el
}

// purge removes every expired entry, from the back to the front.
func (s *Store) purge(now time.Time) {
	for el := s.order.Back(); el != nil; {
		prev := el.Prev()
		if el.Value.(*entry).expiredAt(now) {
			s.remove(el, Expired)
		}
		el = prev
	}
}

// Get returns the live value of key and marks it as used.
func (s *Store) Get(key string) (any, bool) {
	now := s.begin()
	defer s.end()
	el := s.live(key, now)
	if el == nil {
		s.stats.Misses++
		return nil, false
	}
	s.stats.Hits++
	s.order.MoveToFront(el)
	return el.Value.(*entry).value, true
}

// Set stores value under key with the default TTL.
func (s *Store) Set(key string, value any) {
	s.SetTTL(key, value, s.ttl)
}

// SetTTL stores value under key with the given TTL (ttl <= 0 means no expiry).
func (s *Store) SetTTL(key string, value any, ttl time.Duration) {
	now := s.begin()
	defer s.end()
	expires, expiry := ttl > 0, time.Time{}
	if expires {
		expiry = now.Add(ttl)
	}
	if el := s.live(key, now); el != nil {
		e := el.Value.(*entry)
		e.value, e.expires, e.expiry = value, expires, expiry
		s.order.MoveToFront(el)
		return
	}
	if s.order.Len() >= s.cap {
		s.purge(now)
		if s.order.Len() >= s.cap {
			s.remove(s.order.Back(), Capacity)
		}
	}
	s.items[key] = s.order.PushFront(&entry{key, value, expires, expiry})
}

// Delete removes key and reports whether a live entry was removed.
func (s *Store) Delete(key string) bool {
	now := s.begin()
	defer s.end()
	el := s.live(key, now)
	if el == nil {
		return false
	}
	s.remove(el, Deleted)
	return true
}

// Len returns the number of live entries.
func (s *Store) Len() int {
	now := s.begin()
	defer s.end()
	s.purge(now)
	return s.order.Len()
}

// Keys returns the live keys, most recently used first.
func (s *Store) Keys() []string {
	now := s.begin()
	defer s.end()
	s.purge(now)
	keys := make([]string, 0, s.order.Len())
	for el := s.order.Front(); el != nil; el = el.Next() {
		keys = append(keys, el.Value.(*entry).key)
	}
	return keys
}

// CompareAndSwap replaces the value of key by new if it currently equals old.
func (s *Store) CompareAndSwap(key string, old, new any) bool {
	now := s.begin()
	defer s.end()
	el := s.live(key, now)
	if el == nil {
		return false
	}
	e := el.Value.(*entry)
	if e.value != old {
		return false
	}
	e.value = new
	s.order.MoveToFront(el)
	return true
}

// Stats returns a snapshot of the counters.
func (s *Store) Stats() Stats {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.stats
}
