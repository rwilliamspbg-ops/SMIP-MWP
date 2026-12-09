// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright 2026 rwilliamspbg-ops
//
// This file is part of SMIP-MWP.
// SMIP-MWP is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation; either version 3 of the License, or (at your option)
// any later version.
// See the LICENSE file in the project root for details.

package crypto

import (
	"bytes"
	"crypto/hmac"
	"crypto/mlkem"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"io"
	"testing"

	"golang.org/x/crypto/curve25519"
)

// TestHybridKeyExchangeRoundTrip is the minimum regression test for the
// EncapsulationKey768 return-value swap: the responder must return a message
// whose ML-KEM ciphertext decapsulates to the secret used in derivation, and
// both sides must end with the same 64-byte session secret.
func TestHybridKeyExchangeRoundTrip(t *testing.T) {
	initiator, err := NewHybridKEX(rand.Reader)
	if err != nil {
		t.Fatalf("initiator NewHybridKEX: %v", err)
	}
	responder, err := NewHybridKEX(rand.Reader)
	if err != nil {
		t.Fatalf("responder NewHybridKEX: %v", err)
	}

	initiatorPub := initiator.PublicKey()
	if want := 32 + mlkem.EncapsulationKeySize768; len(initiatorPub) != want {
		t.Fatalf("initiator public key length = %d, want %d", len(initiatorPub), want)
	}

	msg, responderSecret, err := responder.Respond(initiatorPub)
	if err != nil {
		t.Fatalf("responder Respond: %v", err)
	}
	if len(responderSecret) != 64 {
		t.Fatalf("responder secret length = %d, want 64", len(responderSecret))
	}
	if got, want := len(msg.Bytes()), 32+mlkem.CiphertextSize768; got != want {
		t.Fatalf("responder message length = %d, want %d", got, want)
	}

	initiatorSecret, err := initiator.Finish(msg.Bytes())
	if err != nil {
		t.Fatalf("initiator Finish: %v", err)
	}
	if !bytes.Equal(responderSecret, initiatorSecret) {
		t.Fatalf("session secrets differ:\n responder = %x\n initiator = %x", responderSecret, initiatorSecret)
	}
}

// TestHybridKeyExchangeIndependentDecapsulation independently decapsulates
// the ML-KEM ciphertext carried in the responder message and recomputes the
// session secret from the initiator's keys and the transcript. This catches a
// responder that writes the shared secret into the ciphertext field or uses a
// transcript different from the one reconstructed by the initiator.
func TestHybridKeyExchangeIndependentDecapsulation(t *testing.T) {
	initSeed := make([]byte, 32+64)
	respSeed := make([]byte, 32+64)
	for i := range initSeed {
		initSeed[i] = byte(i*31 + 7)
	}
	for i := range respSeed {
		respSeed[i] = byte(i*37 + 11)
	}

	initiator, err := NewHybridKEX(bytes.NewReader(initSeed))
	if err != nil {
		t.Fatalf("initiator NewHybridKEX: %v", err)
	}
	responder, err := NewHybridKEX(bytes.NewReader(respSeed))
	if err != nil {
		t.Fatalf("responder NewHybridKEX: %v", err)
	}

	initiatorPub := initiator.PublicKey()
	msg, responderSecret, err := responder.Respond(initiatorPub)
	if err != nil {
		t.Fatalf("responder Respond: %v", err)
	}
	if len(msg.MLKEMCiphertext) != mlkem.CiphertextSize768 {
		t.Fatalf("ML-KEM ciphertext length = %d, want %d", len(msg.MLKEMCiphertext), mlkem.CiphertextSize768)
	}

	// Decapsulate the wire ciphertext with the initiator's key, independently
	// of the responder's encapsulation result.
	decapsulated, err := initiator.mlkemKey.Decapsulate(msg.MLKEMCiphertext[:])
	if err != nil {
		t.Fatalf("independent decapsulation: %v", err)
	}

	x25519SS, err := curve25519.X25519(initiator.x25519Priv[:], responder.x25519Pub[:])
	if err != nil {
		t.Fatalf("independent X25519 DH: %v", err)
	}
	transcript := buildTranscript(initiatorPub[:32], responder.x25519Pub[:], initiatorPub[32:], msg.MLKEMCiphertext[:])
	want, err := deriveSessionSecret(x25519SS, decapsulated, transcript)
	if err != nil {
		t.Fatalf("independent derivation: %v", err)
	}
	if !bytes.Equal(want, responderSecret) {
		t.Fatalf("independent derivation mismatch:\n responder = %x\n independent = %x", responderSecret, want)
	}
}

// TestDeriveSessionSecretKnownAnswer checks the documented HKDF schedule:
// three HKDF-Extract operations followed by one HKDF-Expand. The expected
// value is computed here with a direct RFC 5869 implementation, independent
// of the package's hkdfExtract helper.
func TestDeriveSessionSecretKnownAnswer(t *testing.T) {
	x25519SS := bytes.Repeat([]byte{0x11}, 32)
	mlkemSS := bytes.Repeat([]byte{0x22}, 32)
	transcript := bytes.Repeat([]byte{0x33}, 32)

	got, err := deriveSessionSecret(x25519SS, mlkemSS, transcript)
	if err != nil {
		t.Fatalf("deriveSessionSecret: %v", err)
	}
	if len(got) != 64 {
		t.Fatalf("derived secret length = %d, want 64", len(got))
	}

	want := deriveSessionSecretRFC5869(x25519SS, mlkemSS, transcript)
	if !bytes.Equal(got, want) {
		t.Fatalf("derived secret mismatch:\n got = %x\nwant = %x", got, want)
	}
}

// TestRespondFinishRejectNonCanonicalLengths checks that both fixed-format
// parsers reject inputs that are one byte short or one byte long, not just
// inputs that are too short.
func TestRespondFinishRejectNonCanonicalLengths(t *testing.T) {
	initiator, err := NewHybridKEX(rand.Reader)
	if err != nil {
		t.Fatalf("initiator NewHybridKEX: %v", err)
	}
	responder, err := NewHybridKEX(rand.Reader)
	if err != nil {
		t.Fatalf("responder NewHybridKEX: %v", err)
	}

	initiatorPub := initiator.PublicKey()
	msg, _, err := responder.Respond(initiatorPub)
	if err != nil {
		t.Fatalf("responder Respond: %v", err)
	}
	validResponderMsg := msg.Bytes()

	tests := []struct {
		name string
		call func() error
	}{
		{
			name: "Respond short initiator public key",
			call: func() error {
				_, _, err := responder.Respond(initiatorPub[:len(initiatorPub)-1])
				return err
			},
		},
		{
			name: "Respond long initiator public key",
			call: func() error {
				_, _, err := responder.Respond(appendByte(initiatorPub, 0))
				return err
			},
		},
		{
			name: "Finish short responder message",
			call: func() error {
				_, err := initiator.Finish(validResponderMsg[:len(validResponderMsg)-1])
				return err
			},
		},
		{
			name: "Finish long responder message",
			call: func() error {
				_, err := initiator.Finish(appendByte(validResponderMsg, 0))
				return err
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := tt.call(); err == nil {
				t.Fatalf("accepted non-canonical length; want an invalid-length error")
			}
		})
	}
}

// TestNewHybridKEXUsesProvidedRNGForBothKeys verifies that the supplied reader
// controls both X25519 and ML-KEM key generation, and that a failure while
// reading the ML-KEM seed is propagated instead of silently falling back to
// crypto/rand.
func TestNewHybridKEXUsesProvidedRNGForBothKeys(t *testing.T) {
	// 32-byte X25519 seed followed by the 64-byte ML-KEM-768 seed (d || z).
	seed := make([]byte, 32+64)
	for i := range seed {
		seed[i] = byte(i*31 + 7)
	}

	newKEX := func() (*HybridKeyExchange, error) {
		return NewHybridKEX(bytes.NewReader(seed))
	}

	first, err := newKEX()
	if err != nil {
		t.Fatalf("first NewHybridKEX: %v", err)
	}
	second, err := newKEX()
	if err != nil {
		t.Fatalf("second NewHybridKEX: %v", err)
	}
	if !bytes.Equal(first.PublicKey(), second.PublicKey()) {
		t.Fatalf("public keys differ for identical rng seed; ML-KEM key generation is not driven by rng")
	}

	// Failure while reading the ML-KEM seed must abort key generation.
	if _, err := NewHybridKEX(&failAfterReader{r: bytes.NewReader(seed), remaining: 64}); err == nil {
		t.Fatalf("NewHybridKEX succeeded despite rng failure after 64 bytes; it does not read the ML-KEM seed from rng")
	}
}

type failAfterReader struct {
	r         io.Reader
	remaining int
}

func (r *failAfterReader) Read(p []byte) (int, error) {
	if r.remaining <= 0 {
		return 0, errors.New("rng: read past limit")
	}
	if len(p) > r.remaining {
		p = p[:r.remaining]
	}
	n, err := r.r.Read(p)
	r.remaining -= n
	return n, err
}

func appendByte(b []byte, v byte) []byte {
	out := make([]byte, len(b)+1)
	copy(out, b)
	out[len(b)] = v
	return out
}

// deriveSessionSecretRFC5869 implements the documented schedule directly:
//
//	prk_classical = HKDF-Extract(transcript, x25519_ss)
//	prk_pqc       = HKDF-Extract(transcript, mlkem_ss)
//	combined_prk  = HKDF-Extract(transcript, prk_classical || prk_pqc)
//	session_secret = HKDF-Expand(combined_prk, "smip-mwp-kex-v1", 64)
func deriveSessionSecretRFC5869(x25519SS, mlkemSS, transcript []byte) []byte {
	prkClassical := testHKDFExtract(transcript, x25519SS)
	prkPQC := testHKDFExtract(transcript, mlkemSS)
	combined := make([]byte, 0, len(prkClassical)+len(prkPQC))
	combined = append(combined, prkClassical...)
	combined = append(combined, prkPQC...)
	prkCombined := testHKDFExtract(transcript, combined)
	return testHKDFExpand(prkCombined, []byte("smip-mwp-kex-v1"), 64)
}

func testHKDFExtract(salt, ikm []byte) []byte {
	mac := hmac.New(sha256.New, salt)
	mac.Write(ikm)
	return mac.Sum(nil)
}

func testHKDFExpand(prk, info []byte, length int) []byte {
	out := make([]byte, 0, length)
	var t []byte
	for i := 1; len(out) < length; i++ {
		mac := hmac.New(sha256.New, prk)
		mac.Write(t)
		mac.Write(info)
		mac.Write([]byte{byte(i)})
		t = mac.Sum(nil)
		out = append(out, t...)
	}
	return out[:length]
}
