package kv_test

import (
	"reflect"
	"testing"
	"time"

	"kv"
)

type exampleClock struct{ t time.Time }

func (c *exampleClock) now() time.Time { return c.t }

func TestExampleLRU(t *testing.T) {
	s := kv.New(kv.Options{Capacity: 2})
	s.Set("a", 1)
	s.Set("b", 2)
	if v, ok := s.Get("a"); !ok || v != 1 {
		t.Fatalf("Get(a) = %v, %v", v, ok)
	}
	s.Set("c", 3) // "b" is the least recently used
	if _, ok := s.Get("b"); ok {
		t.Fatal("b should have been evicted")
	}
	if got, want := s.Keys(), []string{"c", "a"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("Keys() = %v, want %v", got, want)
	}
}

func TestExampleTTL(t *testing.T) {
	c := &exampleClock{t: time.Unix(1000, 0)}
	s := kv.New(kv.Options{Capacity: 4, DefaultTTL: time.Minute, Now: c.now})
	s.Set("a", 1)
	s.SetTTL("b", 2, 0) // never expires
	c.t = c.t.Add(time.Minute)
	if _, ok := s.Get("a"); ok {
		t.Fatal("a should be expired at exactly now+ttl")
	}
	if _, ok := s.Get("b"); !ok {
		t.Fatal("b never expires")
	}
	if got, want := s.Stats(), (kv.Stats{Hits: 1, Misses: 1, Expirations: 1}); got != want {
		t.Fatalf("Stats() = %+v, want %+v", got, want)
	}
}

func TestExampleOnEvict(t *testing.T) {
	var log []string
	s := kv.New(kv.Options{Capacity: 1, OnEvict: func(k string, v any, r kv.Reason) {
		log = append(log, k+"/"+r.String())
	}})
	s.Set("a", 1)
	s.Set("b", 2) // evicts a
	s.Delete("b")
	if want := []string{"a/capacity", "b/deleted"}; !reflect.DeepEqual(log, want) {
		t.Fatalf("log = %v, want %v", log, want)
	}
}

func TestExampleCompareAndSwap(t *testing.T) {
	s := kv.New(kv.Options{Capacity: 2})
	s.Set("n", 1)
	if !s.CompareAndSwap("n", 1, 2) {
		t.Fatal("swap should succeed")
	}
	if s.CompareAndSwap("n", 1, 3) {
		t.Fatal("swap should fail: value is now 2")
	}
	if s.CompareAndSwap("missing", nil, 1) {
		t.Fatal("swap on a missing key must fail")
	}
}
