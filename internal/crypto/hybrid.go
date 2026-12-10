// Package crypto implements the SMIP/MWP hybrid post-quantum cryptography layer.
//
// Key exchange: x25519 + ML-KEM-768 (crypto/mlkem, Go 1.24+)
// Key derivation: two-stage HKDF with domain separation
// AEAD: AES-256-GCM (hardware accelerated) with ChaCha20-Poly1305 fallback
// Signing stubs: ML-DSA-65 via cloudflare/circl (when mature)
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.
// SMIP-MWP is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation; either version 3 of the License, or (at your option) any later version.
// See the LICENSE file in the project root for details.

package crypto

import (
	"container/list"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"hash"
	"io"
	"os"
	"runtime"
	"strconv"
	"sync"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
)

// MaxSequenceNumber is the highest sequence number a session will accept before
// requiring a rekey. At 2^48 packets the XOR nonce still has 16 safe bits of
// headroom, but we enforce a conservative limit well before AES-GCM nonce reuse.
const MaxSequenceNumber uint64 = (1 << 48) - 1

// ErrSessionExhausted is returned when a session's sequence counter exceeds
// MaxSequenceNumber. The caller must rekey before sending further packets.
var ErrSessionExhausted = errors.New("crypto: session sequence counter exhausted; rekey required")

const (
	// TagSize is the AEAD authentication tag length in bytes.
	TagSize = 16
	// KeySize is 256-bit AES / ChaCha20 key.
	KeySize = 32
	// NonceSize for GCM / ChaCha20-Poly1305.
	NonceSize = 12
	// MaxHKDFCacheSize bounds in-memory derived session material.
	MaxHKDFCacheSize = 10000

	// Domain-separation labels for HKDF.
	hkdfLabelSession = "smip-mwp-session-v1"
)

var (
	ErrPayloadTooLarge      = errors.New("crypto: payload exceeds per-packet limit")
	ErrInsufficientCapacity = errors.New("crypto: buffer lacks capacity for auth tag")
	ErrCiphertextTooShort   = errors.New("crypto: ciphertext shorter than tag size")
	ErrAuthenticationFailed = errors.New("crypto: AEAD authentication failed")
)

// hkdfCache stores derived session key material to avoid repeated HKDF work
// for the same combinedSecret+sessionInfo input. It is bounded so repeated
// session churn cannot grow memory without limit.
// hkdfCache is a cache providing a read-optimized fast path backed by a
// sharded LRU to bound memory use. The shard count can be configured with
// the `HKDF_CACHE_SHARDS` environment variable for benchmarking/tuning.
var hkdfCache = newHKDFCache(runtime.NumCPU(), MaxHKDFCacheSize)

// sha256Pool provides reusable hashers to avoid repeated allocations for short-lived
// sha256 hash computations (e.g., deriveCacheKey). Hashers obtained from the pool
// must be Reset() before reuse and are returned to the pool after use.
var sha256Pool = sync.Pool{New: func() any { return sha256.New() }}

type hkdfCacheType struct {
	inner *shardedLRU
	fast  sync.Map // map[[32]byte]hkdfCacheEntry - read-optimized fast path
}

func newHKDFCache(requestedShards int, totalMax int) *hkdfCacheType {
	return &hkdfCacheType{inner: newShardedLRU(requestedShards, totalMax)}
}

func (h *hkdfCacheType) Get(key [32]byte) (hkdfCacheEntry, bool) {
	if h == nil {
		return hkdfCacheEntry{}, false
	}
	if v, ok := h.fast.Load(key); ok {
		return v.(hkdfCacheEntry), true
	}
	if e, ok := h.inner.Get(key); ok {
		h.fast.Store(key, e)
		return e, true
	}
	return hkdfCacheEntry{}, false
}

func (h *hkdfCacheType) Put(key [32]byte, val hkdfCacheEntry) {
	if h == nil {
		return
	}
	h.inner.Put(key, val)
	h.fast.Store(key, val)
}

func (h *hkdfCacheType) Len() int {
	if h == nil {
		return 0
	}
	return h.inner.Len()
}

func init() {
	// Allow tuning shard count via env var for benchmarking.
	if v := os.Getenv("HKDF_CACHE_SHARDS"); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			hkdfCache = newHKDFCache(n, MaxHKDFCacheSize)
		}
	}
}

// shardedLRU provides a simple sharded wrapper around the existing lruCache
// implementation. The shard count is rounded up to the next power-of-two so
// shard selection can use a fast mask operation.
type shardedLRU struct {
	shards []*lruCache
	mask   uint64
}

func nextPow2(v int) int {
	if v <= 1 {
		return 1
	}
	n := 1
	for n < v {
		n <<= 1
	}
	return n
}

func newShardedLRU(requestedShards int, totalMaxSize int) *shardedLRU {
	if requestedShards < 1 {
		requestedShards = 1
	}
	shards := nextPow2(requestedShards)
	perShard := totalMaxSize / shards
	if perShard < 1 {
		perShard = 1
	}
	s := &shardedLRU{shards: make([]*lruCache, shards), mask: uint64(shards - 1)}
	for i := 0; i < shards; i++ {
		s.shards[i] = newLRUCache(perShard)
	}
	return s
}

func (s *shardedLRU) shardForKey(key [32]byte) *lruCache {
	idx := binary.BigEndian.Uint64(key[:8]) & s.mask
	return s.shards[idx]
}

func (s *shardedLRU) Get(key [32]byte) (hkdfCacheEntry, bool) {
	if s == nil {
		return hkdfCacheEntry{}, false
	}
	shard := s.shardForKey(key)
	return shard.Get(key)
}

func (s *shardedLRU) Put(key [32]byte, val hkdfCacheEntry) {
	if s == nil {
		return
	}
	shard := s.shardForKey(key)
	shard.Put(key, val)
}

func (s *shardedLRU) Len() int {
	if s == nil {
		return 0
	}
	total := 0
	for _, sh := range s.shards {
		total += sh.Len()
	}
	return total
}

type hkdfCacheEntry struct {
	key       [KeySize]byte
	nonceBase [NonceSize]byte
	seqMask   uint64
}

type lruCacheEntry struct {
	key   [32]byte
	value hkdfCacheEntry
}

type lruCache struct {
	mu      sync.Mutex
	cache   map[[32]byte]*list.Element
	order   *list.List
	maxSize int
}

func newLRUCache(maxSize int) *lruCache {
	if maxSize < 1 {
		maxSize = 1
	}
	// Try to reuse an lruCache from the pool to avoid repeated allocations in benchmarks
	if v := lruCachePool.Get(); v != nil {
		if c, ok := v.(*lruCache); ok {
			// reset internal state
			c.mu.Lock()
			c.cache = make(map[[32]byte]*list.Element, maxSize)
			c.order = list.New()
			c.maxSize = maxSize
			c.mu.Unlock()
			return c
		}
	}
	return &lruCache{
		cache:   make(map[[32]byte]*list.Element, maxSize),
		order:   list.New(),
		maxSize: maxSize,
	}
}

// lruCachePool holds recycled *lruCache objects to reduce allocations in heavy
// benchmark/test workloads. Returned caches are reinitialized by callers.
var lruCachePool = sync.Pool{New: func() any { return &lruCache{} }}

func (c *lruCache) Get(key [32]byte) (hkdfCacheEntry, bool) {
	if c == nil {
		return hkdfCacheEntry{}, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	el, ok := c.cache[key]
	if !ok {
		return hkdfCacheEntry{}, false
	}
	c.order.MoveToFront(el)
	entry := el.Value.(lruCacheEntry)
	return entry.value, true
}

func (c *lruCache) Put(key [32]byte, val hkdfCacheEntry) {
	if c == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.cache[key]; ok {
		el.Value = lruCacheEntry{key: key, value: val}
		c.order.MoveToFront(el)
		return
	}
	el := c.order.PushFront(lruCacheEntry{key: key, value: val})
	c.cache[key] = el
	if c.order.Len() <= c.maxSize {
		return
	}
	back := c.order.Back()
	if back == nil {
		return
	}
	entry := back.Value.(lruCacheEntry)
	delete(c.cache, entry.key)
	c.order.Remove(back)
}

func (c *lruCache) Len() int {
	if c == nil {
		return 0
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.order.Len()
}

func deriveCacheKey(combinedSecret, sessionInfo []byte) [32]byte {
	// Use pooled sha256 hasher to avoid allocating a new hasher and result slice.
	v := sha256Pool.Get()
	h := v.(hash.Hash)
	defer func() {
		h.Reset()
		sha256Pool.Put(h)
	}()
	_, _ = h.Write(combinedSecret)
	_, _ = h.Write(sessionInfo)
	var key [32]byte
	// Sum appends to the provided slice; use zero-length backing array to avoid alloc.
	copy(key[:], h.Sum(key[:0]))
	return key
}

// PrederiveSession computes HKDF-derived session material and stores it in
// the in-memory LRU cache so subsequent NewHybridSession calls avoid the
// HKDF expansion work on the hot path. This is useful to pre-warm caches
// during session establishment.
func PrederiveSession(combinedSecret, sessionInfo []byte) error {
	if combinedSecret == nil || sessionInfo == nil {
		return fmt.Errorf(" PrederiveSession: inputs cannot be nil")
	}
	cacheKey := deriveCacheKey(combinedSecret, sessionInfo)
	if _, ok := hkdfCache.Get(cacheKey); ok {
		return nil
	}

	label := []byte(hkdfLabelSession)
	info := append(label, sessionInfo...)
	r := hkdf.New(sha256.New, combinedSecret, nil, info)

	key := make([]byte, KeySize)
	if _, err := io.ReadFull(r, key); err != nil {
		return fmt.Errorf("crypto: HKDF key derivation: %w", err)
	}

	var nonceBase [NonceSize]byte
	if _, err := io.ReadFull(r, nonceBase[:]); err != nil {
		return fmt.Errorf("crypto: nonce base derivation: %w", err)
	}

	var mask [8]byte
	if _, err := io.ReadFull(r, mask[:]); err != nil {
		return fmt.Errorf("crypto: seqMask derivation: %w", err)
	}

	var entry hkdfCacheEntry
	copy(entry.key[:], key)
	copy(entry.nonceBase[:], nonceBase[:])
	entry.seqMask = binary.BigEndian.Uint64(mask[:])
	hkdfCache.Put(cacheKey, entry)
	return nil
}

// HybridSession holds the symmetric AEAD state derived from a hybrid KEX.
// One HybridSession exists per sovereign tunnel. Encrypt/Decrypt use pooled
// per-call nonce buffers and the replay window has its own mutex, so the
// documented methods are safe for concurrent callers. Callers must not share
// payload buffers they expect to mutate concurrently.
type HybridSession struct {
	aead      cipher.AEAD
	nonceBase [NonceSize]byte // randomised per-session; XOR'd with seq counter
	seqMask   uint64          // extra entropy mixed into nonce

	// replay, when non-nil, enforces a receiver-side sliding window on seq.
	// It is nil by default, which keeps NewHybridSession allocation-free on
	// the zero-copy hot path.
	replay        *ReplayWindow
	replayMu      sync.Mutex
	replayScratch []byte // reused scratch buffer for the replay-enabled path
}

// SessionOption configures a HybridSession at construction time.
type SessionOption func(*HybridSession)

// WithReplayWindow installs a receiver-side sliding replay window that retains
// the most recent windowSize sequence numbers. The window is applied by
// DecryptInPlace/Decrypt: duplicates and below-floor sequence numbers are
// rejected with ErrReplayDetected and do not advance the window.
//
// This is the production opt-in for the AF_XDP receive path: construct the
// session with NewHybridSessionWithReplay (or NewHybridSessionWithOptions and
// WithReplayWindow) and pass it as afxdp.Session.CryptoState. Without this
// option, NewHybridSession has no replay state and preserves the previous
// behavior, including accepting duplicate sequence numbers.
func WithReplayWindow(windowSize uint64) SessionOption {
	return func(s *HybridSession) {
		s.replay = NewReplayWindowSize(windowSize)
	}
}

// NewHybridSession derives a session from combinedSecret (output of hybrid KEX HKDF)
// and sessionInfo (e.g. SrcID || DstID || FlowLabel for domain separation).
//
// No replay protection is installed by default. Use
// NewHybridSessionWithReplay when the receive path must reject replays.
func NewHybridSession(combinedSecret, sessionInfo []byte) (*HybridSession, error) {
	return newHybridSession(combinedSecret, sessionInfo)
}

// NewHybridSessionWithOptions derives a session and applies the supplied options.
func NewHybridSessionWithOptions(combinedSecret, sessionInfo []byte, opts ...SessionOption) (*HybridSession, error) {
	s, err := newHybridSession(combinedSecret, sessionInfo)
	if err != nil {
		return nil, err
	}
	for _, opt := range opts {
		opt(s)
	}
	return s, nil
}

// NewHybridSessionWithReplay derives a session with a receiver-side replay
// window of windowSize sequence numbers. See WithReplayWindow.
func NewHybridSessionWithReplay(combinedSecret, sessionInfo []byte, windowSize uint64) (*HybridSession, error) {
	return NewHybridSessionWithOptions(combinedSecret, sessionInfo, WithReplayWindow(windowSize))
}

func newHybridSession(combinedSecret, sessionInfo []byte) (*HybridSession, error) {
	// First check small cache to avoid re-running HKDF for identical inputs.
	cacheKey := deriveCacheKey(combinedSecret, sessionInfo)
	if e, ok := hkdfCache.Get(cacheKey); ok {
		aead, err := newAEAD(e.key[:])
		if err != nil {
			return nil, err
		}
		s := &HybridSession{aead: aead}
		copy(s.nonceBase[:], e.nonceBase[:])
		s.seqMask = e.seqMask
		return s, nil
	}

	// HKDF-Expand: extract session key material
	label := []byte(hkdfLabelSession)
	info := append(label, sessionInfo...) //nolint:gocritic
	r := hkdf.New(sha256.New, combinedSecret, nil, info)

	key := make([]byte, KeySize)
	if _, err := io.ReadFull(r, key); err != nil {
		return nil, fmt.Errorf("crypto: HKDF key derivation: %w", err)
	}

	// Prefer AES-256-GCM (hardware-accelerated on amd64/arm64).
	aead, err := newAEAD(key)
	if err != nil {
		return nil, err
	}

	// Deterministically derive nonce base and seqMask from the HKDF stream so
	// both peers holding the same combinedSecret and sessionInfo derive the
	// identical session state.
	var nonceBase [NonceSize]byte
	if _, err := io.ReadFull(r, nonceBase[:]); err != nil {
		return nil, fmt.Errorf("crypto: nonce base derivation: %w", err)
	}

	var mask [8]byte
	if _, err := io.ReadFull(r, mask[:]); err != nil {
		return nil, fmt.Errorf("crypto: seqMask derivation: %w", err)
	}

	s := &HybridSession{aead: aead}
	copy(s.nonceBase[:], nonceBase[:])
	s.seqMask = binary.BigEndian.Uint64(mask[:])

	// Store into cache for subsequent calls.
	var entry hkdfCacheEntry
	copy(entry.key[:], key)
	copy(entry.nonceBase[:], nonceBase[:])
	entry.seqMask = s.seqMask
	hkdfCache.Put(cacheKey, entry)

	return s, nil
}

// ExportDerivedSessionMaterial derives session key, nonceBase and seqMask and
// returns them. This mirrors the HKDF expansion used by NewHybridSession.
func ExportDerivedSessionMaterial(combinedSecret, sessionInfo []byte) (key []byte, nonceBase []byte, seqMask uint64, err error) {
	if combinedSecret == nil || sessionInfo == nil {
		return nil, nil, 0, fmt.Errorf("ExportDerivedSessionMaterial: inputs cannot be nil")
	}
	label := []byte(hkdfLabelSession)
	info := append(label, sessionInfo...)
	r := hkdf.New(sha256.New, combinedSecret, nil, info)

	key = make([]byte, KeySize)
	if _, err := io.ReadFull(r, key); err != nil {
		return nil, nil, 0, fmt.Errorf("crypto: HKDF key derivation: %w", err)
	}

	nonceBaseArr := make([]byte, NonceSize)
	if _, err := io.ReadFull(r, nonceBaseArr); err != nil {
		return nil, nil, 0, fmt.Errorf("crypto: nonce base derivation: %w", err)
	}

	mask := make([]byte, 8)
	if _, err := io.ReadFull(r, mask); err != nil {
		return nil, nil, 0, fmt.Errorf("crypto: seqMask derivation: %w", err)
	}

	seqMask = binary.BigEndian.Uint64(mask)
	return key, nonceBaseArr, seqMask, nil
}

// newAEAD selects AES-256-GCM when available, falling back to ChaCha20-Poly1305.
func newAEAD(key []byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key)
	if err == nil {
		gcm, err := cipher.NewGCM(block)
		if err == nil {
			return gcm, nil
		}
	}
	// Fallback: pure-Go ChaCha20-Poly1305 (constant-time, ARM-friendly).
	return chacha20poly1305.New(key)
}

// hybridNoncePool recycles per-call nonce buffers. Each withNonce call gets a
// private buffer, so concurrent encrypt/decrypt calls cannot observe or share
// nonce state; the buffer is returned only after f completes.
var hybridNoncePool = sync.Pool{
	New: func() any {
		nonce := [NonceSize]byte{}
		return &nonce
	},
}

// withNonce runs f with the session nonce for seq. Callers must not retain
// nonce after f returns.
func (s *HybridSession) withNonce(seq uint64, f func(nonce []byte)) {
	noncePtr := hybridNoncePool.Get().(*[NonceSize]byte)
	nonce := noncePtr[:]
	defer hybridNoncePool.Put(noncePtr)
	copy(nonce, s.nonceBase[:])
	// XOR last 8 bytes with (seq ^ seqMask) — counters never repeat for this session.
	existing := binary.BigEndian.Uint64(nonce[4:])
	binary.BigEndian.PutUint64(nonce[4:], existing^seq^s.seqMask)
	f(nonce)
}

// aadFromSeq encodes the sequence number as 8-byte big-endian AAD,
// binding the packet sequence number to the ciphertext so that headers
// cannot be spliced across sessions or out of order without detection.
func aadFromSeq(seq uint64) []byte {
	var buf [8]byte
	binary.BigEndian.PutUint64(buf[:], seq)
	return buf[:]
}

// This is the zero-copy hot path used by the AF_XDP forwarder.
func (s *HybridSession) EncryptInPlace(payload []byte, seq uint64) error {
	if seq > MaxSequenceNumber {
		return ErrSessionExhausted
	}
	if len(payload) > (1 << 24) {
		return ErrPayloadTooLarge
	}
	if cap(payload) < len(payload)+TagSize {
		return ErrInsufficientCapacity
	}
	s.withNonce(seq, func(nonce []byte) {
		originalLen := len(payload)
		// Extend slice to accommodate tag; Seal writes cipher + tag starting at dst[:0].
		extended := payload[:originalLen+TagSize]
		s.aead.Seal(extended[:0], nonce, payload[:originalLen], aadFromSeq(seq))
	})
	return nil
}

// EncryptTo encrypts plaintext into dst and returns ciphertext+tag written to dst.
//
// dst must have capacity for len(plaintext)+TagSize.
func (s *HybridSession) EncryptTo(dst, plaintext []byte, seq uint64) ([]byte, error) {
	if seq > MaxSequenceNumber {
		return nil, ErrSessionExhausted
	}
	if len(plaintext) > (1 << 24) {
		return nil, ErrPayloadTooLarge
	}
	if cap(dst) < len(plaintext)+TagSize {
		return nil, ErrInsufficientCapacity
	}
	var out []byte
	s.withNonce(seq, func(nonce []byte) {
		out = dst[:len(plaintext)+TagSize]
		s.aead.Seal(out[:0], nonce, plaintext, aadFromSeq(seq))
	})
	return out, nil
}

// DecryptInPlace decrypts and authenticates in-place (removes tag, returns plaintext slice).
// When a replay window was configured at construction (NewHybridSessionWithReplay),
// sequence numbers are checked against that window after authentication succeeds;
// duplicates and below-floor packets return ErrReplayDetected and leave the window
// unchanged. The caller's buffer is left intact on a replay rejection. With the
// default NewHybridSession (no window) the behavior and zero-copy path are unchanged.
func (s *HybridSession) DecryptInPlace(payload []byte, seq uint64) ([]byte, error) {
	if len(payload) < TagSize {
		return nil, ErrCiphertextTooShort
	}
	if s.replay == nil {
		// Zero-copy hot path: unchanged when no replay window is configured.
		var plaintext []byte
		var err error
		s.withNonce(seq, func(nonce []byte) {
			plaintext, err = s.aead.Open(payload[:0], nonce, payload, aadFromSeq(seq))
		})
		if err != nil {
			return nil, ErrAuthenticationFailed
		}
		return plaintext, nil
	}

	// Replay-enabled path: authenticate a scratch copy so a rejected packet
	// cannot overwrite the caller's buffer, and only advance the window after
	// the AEAD tag (which binds seq via AAD) verifies. An unauthenticated
	// packet therefore never mutates the window, matching the Lean model.
	s.replayMu.Lock()
	defer s.replayMu.Unlock()

	var plaintext []byte
	var err error
	s.withNonce(seq, func(nonce []byte) {
		scratch := s.replayScratch
		if cap(scratch) < len(payload) {
			scratch = make([]byte, len(payload))
			s.replayScratch = scratch
		} else {
			scratch = scratch[:len(payload)]
		}
		copy(scratch, payload)
		plaintext, err = s.aead.Open(scratch[:0], nonce, scratch, aadFromSeq(seq))
	})
	if err != nil {
		return nil, ErrAuthenticationFailed
	}
	if !s.replay.Accept(seq) {
		return nil, ErrReplayDetected
	}
	// Copy back so the in-place contract holds for UMEM/zero-copy callers.
	copy(payload[:len(plaintext)], plaintext)
	return payload[:len(plaintext)], nil
}

// Encrypt returns a newly allocated ciphertext+tag buffer (slow path / handshake use).
func (s *HybridSession) Encrypt(plaintext []byte, seq uint64) ([]byte, error) {
	out := make([]byte, len(plaintext)+TagSize)
	copy(out, plaintext)
	if err := s.EncryptInPlace(out[:len(plaintext)], seq); err != nil {
		return nil, err
	}
	return out[:len(plaintext)+TagSize], nil
}

// Decrypt returns a newly allocated plaintext (slow path / handshake use).
func (s *HybridSession) Decrypt(ciphertext []byte, seq uint64) ([]byte, error) {
	buf := make([]byte, len(ciphertext))
	copy(buf, ciphertext)
	return s.DecryptInPlace(buf, seq)
}
