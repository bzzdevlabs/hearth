package kv_test

import (
	"fmt"
	"reflect"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"kv"
)

type hClock struct {
	mu    sync.Mutex
	t     time.Time
	calls int
}

func (c *hClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.calls++
	return c.t
}

func (c *hClock) Add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

func (c *hClock) Calls() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.calls
}

type hLog struct {
	mu    sync.Mutex
	items []string
}

func (l *hLog) add(k string, v any, r kv.Reason) {
	l.mu.Lock()
	l.items = append(l.items, fmt.Sprintf("%s=%v/%s", k, v, r))
	l.mu.Unlock()
}

func (l *hLog) get() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]string(nil), l.items...)
}

func hNew(capacity int, ttl time.Duration) (*kv.Store, *hClock, *hLog) {
	c := &hClock{t: time.Unix(1_000_000, 0)}
	l := &hLog{}
	s := kv.New(kv.Options{Capacity: capacity, DefaultTTL: ttl, Now: c.Now, OnEvict: l.add})
	return s, c, l
}

func hWant(t *testing.T, what string, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("%s: got %v, want %v", what, got, want)
	}
}

func hKeys(t *testing.T, s *kv.Store, want ...string) {
	t.Helper()
	if want == nil {
		want = []string{}
	}
	got := s.Keys()
	if got == nil {
		got = []string{}
	}
	hWant(t, "Keys", got, want)
}

func hPanics(f func()) (panicked bool) {
	defer func() { panicked = recover() != nil }()
	f()
	return
}

func TestNewPanicsOnZeroCapacity(t *testing.T) {
	if !hPanics(func() { kv.New(kv.Options{Capacity: 0}) }) {
		t.Fatal("expected panic")
	}
}

func TestNewPanicsOnNegativeCapacity(t *testing.T) {
	if !hPanics(func() { kv.New(kv.Options{Capacity: -3}) }) {
		t.Fatal("expected panic")
	}
}

func TestNewDoesNotReadClock(t *testing.T) {
	c := &hClock{t: time.Unix(5, 0)}
	kv.New(kv.Options{Capacity: 1, Now: c.Now})
	hWant(t, "clock calls", c.Calls(), 0)
}

func TestSetGetAndReplace(t *testing.T) {
	s, _, l := hNew(3, 0)
	s.Set("a", 1)
	s.Set("a", 2)
	v, ok := s.Get("a")
	hWant(t, "value", []any{v, ok}, []any{2, true})
	hWant(t, "len", s.Len(), 1)
	hWant(t, "callbacks", l.get(), []string(nil))
}

func TestGetMissCounts(t *testing.T) {
	s, _, _ := hNew(2, 0)
	v, ok := s.Get("nope")
	hWant(t, "result", []any{v, ok}, []any{nil, false})
	hWant(t, "stats", s.Stats(), kv.Stats{Misses: 1})
}

func TestGetHitCountsAndRefreshesRecency(t *testing.T) {
	s, _, _ := hNew(3, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	s.Set("c", 3)
	s.Get("a")
	hKeys(t, s, "a", "c", "b")
	hWant(t, "stats", s.Stats(), kv.Stats{Hits: 1})
}

func TestEvictsLeastRecentlyUsedWithCallback(t *testing.T) {
	s, _, l := hNew(2, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	s.Get("a")
	s.Set("c", 3)
	hKeys(t, s, "c", "a")
	hWant(t, "callbacks", l.get(), []string{"b=2/capacity"})
	hWant(t, "stats", s.Stats(), kv.Stats{Hits: 1, Evictions: 1})
}

func TestSetExistingRefreshesRecencyWithoutEviction(t *testing.T) {
	s, _, l := hNew(2, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	s.Set("a", 10)
	hKeys(t, s, "a", "b")
	s.Set("c", 3)
	hKeys(t, s, "c", "a")
	hWant(t, "callbacks", l.get(), []string{"b=2/capacity"})
}

func TestKeysAreMostRecentFirstAndFresh(t *testing.T) {
	s, _, _ := hNew(4, 0)
	for _, k := range []string{"a", "b", "c", "d"} {
		s.Set(k, k)
	}
	s.Get("b")
	keys := s.Keys()
	hWant(t, "keys", keys, []string{"b", "d", "c", "a"})
	keys[0] = "zzz"
	hKeys(t, s, "b", "d", "c", "a")
}

func TestKeysAndLenDoNotChangeOrderOrCounters(t *testing.T) {
	s, _, _ := hNew(3, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	s.Len()
	s.Keys()
	s.Set("c", 3)
	s.Set("d", 4)
	hKeys(t, s, "d", "c", "b")
	hWant(t, "stats", s.Stats(), kv.Stats{Evictions: 1})
}

func TestTTLExpiresExactlyAtBoundary(t *testing.T) {
	s, c, _ := hNew(2, 0)
	s.SetTTL("a", 1, 10*time.Second)
	c.Add(10*time.Second - time.Nanosecond)
	if _, ok := s.Get("a"); !ok {
		t.Fatal("must still be live 1ns before the expiry")
	}
	c.Add(time.Nanosecond)
	if _, ok := s.Get("a"); ok {
		t.Fatal("must be expired at exactly now+ttl")
	}
}

func TestDefaultTTLAppliesToSet(t *testing.T) {
	s, c, _ := hNew(2, time.Minute)
	s.Set("a", 1)
	c.Add(time.Minute)
	if _, ok := s.Get("a"); ok {
		t.Fatal("expected expiry through the default TTL")
	}
}

func TestSetTTLOverridesDefault(t *testing.T) {
	s, c, _ := hNew(2, time.Minute)
	s.SetTTL("a", 1, time.Hour)
	c.Add(2 * time.Minute)
	if _, ok := s.Get("a"); !ok {
		t.Fatal("explicit ttl must override the default")
	}
}

func TestZeroTTLMeansNoExpiryEvenWithDefault(t *testing.T) {
	s, c, _ := hNew(2, time.Minute)
	s.SetTTL("a", 1, 0)
	c.Add(1000 * time.Hour)
	if _, ok := s.Get("a"); !ok {
		t.Fatal("ttl 0 must never expire")
	}
}

func TestNegativeTTLMeansNoExpiry(t *testing.T) {
	s, c, _ := hNew(2, 0)
	s.SetTTL("a", 1, -time.Second)
	c.Add(time.Hour)
	if _, ok := s.Get("a"); !ok {
		t.Fatal("negative ttl must never expire")
	}
}

func TestSetOnLiveKeyResetsTTL(t *testing.T) {
	s, c, _ := hNew(2, time.Minute)
	s.Set("a", 1)
	c.Add(50 * time.Second)
	s.Set("a", 2)
	c.Add(50 * time.Second)
	if v, ok := s.Get("a"); !ok || v != 2 {
		t.Fatalf("TTL must restart on Set: %v %v", v, ok)
	}
}

func TestSetWithoutTTLRemovesOldTTL(t *testing.T) {
	s, c, _ := hNew(2, 0)
	s.SetTTL("a", 1, time.Minute)
	s.Set("a", 2)
	c.Add(time.Hour)
	if _, ok := s.Get("a"); !ok {
		t.Fatal("Set with no default TTL must clear the old TTL")
	}
}

func TestSetTTLOnLiveKeyReplacesLongerTTLByShorter(t *testing.T) {
	s, c, _ := hNew(2, 0)
	s.SetTTL("a", 1, time.Hour)
	s.SetTTL("a", 2, time.Second)
	c.Add(time.Second)
	if _, ok := s.Get("a"); ok {
		t.Fatal("the new, shorter TTL must apply")
	}
}

func TestExpiredGetIsMissWithExpiredCallback(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.SetTTL("a", "va", time.Second)
	s.Set("b", "vb")
	c.Add(time.Second)
	v, ok := s.Get("a")
	hWant(t, "result", []any{v, ok}, []any{nil, false})
	hWant(t, "stats", s.Stats(), kv.Stats{Misses: 1, Expirations: 1})
	hWant(t, "callbacks", l.get(), []string{"a=va/expired"})
	hKeys(t, s, "b")
}

func TestStatsDoesNotPurgeNorReadClock(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.SetTTL("a", 1, time.Second)
	c.Add(time.Hour)
	before := c.Calls()
	hWant(t, "stats", s.Stats(), kv.Stats{})
	hWant(t, "clock calls", c.Calls(), before)
	hWant(t, "callbacks", l.get(), []string(nil))
	hWant(t, "len", s.Len(), 0)
	hWant(t, "stats after Len", s.Stats(), kv.Stats{Expirations: 1})
}

func TestLenAndKeysPurgeExpiredBackToFront(t *testing.T) {
	s, c, l := hNew(5, 0)
	s.SetTTL("a", 1, time.Second)
	s.Set("b", 2)
	s.SetTTL("c", 3, time.Second)
	s.SetTTL("d", 4, time.Hour)
	s.SetTTL("e", 5, time.Second)
	c.Add(time.Minute)
	hKeys(t, s, "d", "b")
	hWant(t, "callbacks", l.get(), []string{"a=1/expired", "c=3/expired", "e=5/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 3})
}

func TestExpiredEntriesCountTowardCapacityUntilRemoved(t *testing.T) {
	s, c, l := hNew(2, 0)
	s.SetTTL("a", 1, time.Second)
	s.SetTTL("b", 2, time.Second)
	c.Add(time.Second)
	s.Set("c", 3)
	hWant(t, "callbacks", l.get(), []string{"a=1/expired", "b=2/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 2})
	hKeys(t, s, "c")
}

func TestFullStorePurgesExpiredBeforeEvictingLive(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.Set("old", 1)
	s.SetTTL("mid", 2, time.Second)
	s.Set("new", 3)
	c.Add(time.Second)
	s.Set("x", 4)
	hKeys(t, s, "x", "new", "old")
	hWant(t, "callbacks", l.get(), []string{"mid=2/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 1})
}

func TestFullStoreExpiredThenCapacityOrder(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.Set("a", 1)
	s.SetTTL("b", 2, time.Second)
	s.Set("c", 3)
	s.SetTTL("d", 4, time.Second) // evicts a
	c.Add(time.Second)            // b and d expired; c live
	s.Set("e", 5)
	s.Set("f", 6)
	s.Set("g", 7) // full again: c, e, f ... capacity eviction of c
	hWant(t, "callbacks", l.get(), []string{"a=1/capacity", "b=2/expired", "d=4/expired", "c=3/capacity"})
	hWant(t, "stats", s.Stats(), kv.Stats{Evictions: 2, Expirations: 2})
	hKeys(t, s, "g", "f", "e")
}

func TestNotFullStoreKeepsExpiredEntriesUntouched(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.SetTTL("a", 1, time.Second)
	c.Add(time.Second)
	s.Set("b", 2)
	hWant(t, "callbacks", l.get(), []string(nil))
	hWant(t, "stats", s.Stats(), kv.Stats{})
	hWant(t, "len", s.Len(), 1)
}

func TestSetOnExpiredKeyReportsExpiredNotCapacity(t *testing.T) {
	s, c, l := hNew(2, 0)
	s.SetTTL("a", "old", time.Second)
	s.Set("b", 2)
	c.Add(time.Second)
	s.Set("a", "new")
	hWant(t, "callbacks", l.get(), []string{"a=old/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 1})
	hKeys(t, s, "a", "b")
}

func TestDeleteLive(t *testing.T) {
	s, _, l := hNew(3, 0)
	s.Set("a", 1)
	hWant(t, "delete", s.Delete("a"), true)
	hWant(t, "callbacks", l.get(), []string{"a=1/deleted"})
	hWant(t, "stats", s.Stats(), kv.Stats{})
	hWant(t, "len", s.Len(), 0)
	_, ok := s.Get("a")
	hWant(t, "get after delete", ok, false)
}

func TestDeleteMissing(t *testing.T) {
	s, _, l := hNew(3, 0)
	hWant(t, "delete", s.Delete("zz"), false)
	hWant(t, "callbacks", l.get(), []string(nil))
	hWant(t, "stats", s.Stats(), kv.Stats{})
}

func TestDeleteExpiredIsExpirationNotDeletion(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.SetTTL("a", 1, time.Second)
	c.Add(time.Second)
	hWant(t, "delete", s.Delete("a"), false)
	hWant(t, "callbacks", l.get(), []string{"a=1/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 1})
}

func TestCompareAndSwapSuccessMovesToFront(t *testing.T) {
	s, _, l := hNew(3, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	s.Set("c", 3)
	hWant(t, "cas", s.CompareAndSwap("a", 1, 100), true)
	hKeys(t, s, "a", "c", "b")
	v, _ := s.Get("a")
	hWant(t, "value", v, 100)
	hWant(t, "callbacks", l.get(), []string(nil))
}

func TestCompareAndSwapKeepsExpiry(t *testing.T) {
	s, c, _ := hNew(2, 0)
	s.SetTTL("a", 1, 10*time.Second)
	c.Add(5 * time.Second)
	hWant(t, "cas", s.CompareAndSwap("a", 1, 2), true)
	c.Add(5 * time.Second)
	if _, ok := s.Get("a"); ok {
		t.Fatal("CompareAndSwap must not reset the TTL")
	}
}

func TestCompareAndSwapMismatchChangesNothing(t *testing.T) {
	s, _, _ := hNew(3, 0)
	s.Set("a", 1)
	s.Set("b", 2)
	hWant(t, "cas", s.CompareAndSwap("a", 99, 5), false)
	hKeys(t, s, "b", "a")
	v, _ := s.Get("a")
	hWant(t, "value", v, 1)
}

func TestCompareAndSwapMissingKey(t *testing.T) {
	s, _, l := hNew(3, 0)
	hWant(t, "cas", s.CompareAndSwap("a", nil, 1), false)
	hWant(t, "len", s.Len(), 0)
	hWant(t, "stats", s.Stats(), kv.Stats{})
	hWant(t, "callbacks", l.get(), []string(nil))
}

func TestCompareAndSwapExpiredKey(t *testing.T) {
	s, c, l := hNew(3, 0)
	s.SetTTL("a", 1, time.Second)
	c.Add(time.Second)
	hWant(t, "cas", s.CompareAndSwap("a", 1, 2), false)
	hWant(t, "callbacks", l.get(), []string{"a=1/expired"})
	hWant(t, "stats", s.Stats(), kv.Stats{Expirations: 1})
}

func TestCompareAndSwapUsesInterfaceEquality(t *testing.T) {
	s, _, _ := hNew(3, 0)
	s.Set("n", nil)
	s.Set("i", 1)
	hWant(t, "nil==nil", s.CompareAndSwap("n", nil, "x"), true)
	hWant(t, "int vs int64", s.CompareAndSwap("i", int64(1), 2), false)
	hWant(t, "int vs int", s.CompareAndSwap("i", 1, 2), true)
}

func TestCompareAndSwapUncomparablePanicsAndStoreStaysUsable(t *testing.T) {
	s, _, _ := hNew(3, 0)
	s.Set("s", []int{1})
	if !hPanics(func() { s.CompareAndSwap("s", []int{1}, 2) }) {
		t.Fatal("expected panic from == on slices")
	}
	done := make(chan int, 1)
	go func() { done <- s.Len() }()
	select {
	case n := <-done:
		hWant(t, "len", n, 1)
	case <-time.After(2 * time.Second):
		t.Fatal("store is deadlocked after the panic")
	}
}

func TestCallbackMayCallStoreWithoutDeadlock(t *testing.T) {
	c := &hClock{t: time.Unix(10, 0)}
	var s *kv.Store
	var seen []string
	s = kv.New(kv.Options{Capacity: 1, Now: c.Now, OnEvict: func(k string, v any, r kv.Reason) {
		_, ok := s.Get(k)
		seen = append(seen, fmt.Sprintf("%s:%v:len%d", k, ok, s.Len()))
		if k == "a" {
			s.Set("from-callback", 0) // re-entrant write: evicts b, whose callback runs nested
		}
	}})
	done := make(chan struct{})
	go func() {
		defer close(done)
		s.Set("a", 1)
		s.Set("b", 2)
	}()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("deadlock: OnEvict is called while the lock is held")
	}
	hWant(t, "seen", seen, []string{"a:false:len1", "b:false:len1"})
}

func TestCallbackRunsBeforeMethodReturns(t *testing.T) {
	var n int
	s := kv.New(kv.Options{Capacity: 1, OnEvict: func(string, any, kv.Reason) { n++ }})
	s.Set("a", 1)
	s.Set("b", 2)
	hWant(t, "after Set", n, 1)
	s.Delete("b")
	hWant(t, "after Delete", n, 2)
}

func TestCallbackSeesUpdatedStats(t *testing.T) {
	var s *kv.Store
	var got []kv.Stats
	c := &hClock{t: time.Unix(10, 0)}
	s = kv.New(kv.Options{Capacity: 2, Now: c.Now, OnEvict: func(string, any, kv.Reason) { got = append(got, s.Stats()) }})
	s.Set("a", 1)
	s.SetTTL("b", 2, time.Second)
	s.Set("c", 3)
	c.Add(time.Second)
	s.Len()
	hWant(t, "stats seen", got, []kv.Stats{{Evictions: 1}, {Evictions: 1, Expirations: 1}})
}

func TestClockReadOncePerCall(t *testing.T) {
	s, c, _ := hNew(2, time.Minute)
	n := 0
	step := func(name string, f func()) {
		t.Helper()
		before := c.Calls()
		f()
		n++
		hWant(t, name+" clock reads", c.Calls()-before, 1)
	}
	step("Set", func() { s.Set("a", 1) })
	step("SetTTL", func() { s.SetTTL("b", 1, time.Second) })
	step("Set full", func() { s.Set("c", 1) })
	step("Get", func() { s.Get("c") })
	step("CAS", func() { s.CompareAndSwap("c", 1, 2) })
	step("Delete", func() { s.Delete("c") })
	step("Len", func() { s.Len() })
	step("Keys", func() { s.Keys() })
}

func TestReasonStrings(t *testing.T) {
	hWant(t, "strings", []string{kv.Capacity.String(), kv.Expired.String(), kv.Deleted.String(), kv.Reason(0).String(), kv.Reason(9).String()},
		[]string{"capacity", "expired", "deleted", "unknown", "unknown"})
}

func TestConcurrentMixedOperationsRespectInvariants(t *testing.T) {
	c := &hClock{t: time.Unix(0, 0)}
	var removed atomic.Int64
	s := kv.New(kv.Options{Capacity: 16, DefaultTTL: 5 * time.Millisecond, Now: c.Now,
		OnEvict: func(string, any, kv.Reason) { removed.Add(1) }})
	var gets atomic.Int64
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			for i := 0; i < 400; i++ {
				k := fmt.Sprintf("k%d", (g*7+i)%40)
				switch i % 6 {
				case 0, 1:
					s.Set(k, i)
				case 2:
					s.Get(k)
					gets.Add(1)
				case 3:
					s.CompareAndSwap(k, i-3, i)
				case 4:
					s.Delete(k)
				default:
					if n := s.Len(); n > 16 {
						t.Errorf("Len %d exceeds capacity", n)
					}
					if g == 0 && i%12 == 5 {
						c.Add(time.Millisecond)
					}
					s.Keys()
				}
			}
		}(g)
	}
	wg.Wait()
	st := s.Stats()
	hWant(t, "hits+misses", st.Hits+st.Misses, uint64(gets.Load()))
	n := s.Len()
	if n > 16 {
		t.Fatalf("Len %d exceeds capacity", n)
	}
	if st = s.Stats(); removed.Load() < int64(st.Evictions+st.Expirations) {
		t.Fatalf("callbacks %d < evictions+expirations %d", removed.Load(), st.Evictions+st.Expirations)
	}
}

func TestConcurrentSetsAccountForEveryEntry(t *testing.T) {
	var removed atomic.Int64
	s := kv.New(kv.Options{Capacity: 10, OnEvict: func(string, any, kv.Reason) { removed.Add(1) }})
	var wg sync.WaitGroup
	const workers, per = 8, 250
	for g := 0; g < workers; g++ {
		wg.Add(1)
		go func(g int) {
			defer wg.Done()
			for i := 0; i < per; i++ {
				s.Set(fmt.Sprintf("g%d-%d", g, i), i)
			}
		}(g)
	}
	wg.Wait()
	hWant(t, "len", s.Len(), 10)
	hWant(t, "evictions", s.Stats().Evictions, uint64(workers*per-10))
	hWant(t, "callbacks", removed.Load(), int64(workers*per-10))
}

func TestConcurrentCompareAndSwapIncrementIsAtomic(t *testing.T) {
	s, _, _ := hNew(4, 0)
	s.Set("n", 0)
	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for done := 0; done < 100; {
				v, _ := s.Get("n")
				if s.CompareAndSwap("n", v, v.(int)+1) {
					done++
				}
			}
		}()
	}
	wg.Wait()
	v, _ := s.Get("n")
	hWant(t, "counter", v, 800)
}
