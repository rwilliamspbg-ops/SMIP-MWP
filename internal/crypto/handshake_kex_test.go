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
	"crypto/sha256"
	"testing"
)

// TestHybridKEXRoundTrip verifies that the internal handshake implementation
// produces identical session secrets on both sides.
func TestHybridKEXRoundTrip(t *testing.T) {
	initiator, err := NewHybridKEX()
	if err != nil {
		t.Fatalf("initiator NewHybridKEX: %v", err)
	}
	responder, err := NewHybridKEX()
	if err != nil {
		t.Fatalf("responder NewHybridKEX: %v", err)
	}

	initiatorPub, err := initiator.PublicKey()
	if err != nil {
		t.Fatalf("initiator PublicKey: %v", err)
	}
	msg, responderSecret, err := responder.Respond(initiatorPub)
	if err != nil {
		t.Fatalf("responder Respond: %v", err)
	}
	initiatorSecret, err := initiator.Finish(msg)
	if err != nil {
		t.Fatalf("initiator Finish: %v", err)
	}
	if !bytes.Equal(responderSecret, initiatorSecret) {
		t.Fatalf("session secrets differ:\n responder = %x\n initiator = %x", responderSecret, initiatorSecret)
	}
}

// TestHybridKEXRejectsNonCanonicalLengths checks that both fixed-format
// parsers reject inputs that are one byte short or one byte long.
func TestHybridKEXRejectsNonCanonicalLengths(t *testing.T) {
	initiator, err := NewHybridKEX()
	if err != nil {
		t.Fatalf("initiator NewHybridKEX: %v", err)
	}
	responder, err := NewHybridKEX()
	if err != nil {
		t.Fatalf("responder NewHybridKEX: %v", err)
	}

	initiatorPub, err := initiator.PublicKey()
	if err != nil {
		t.Fatalf("initiator PublicKey: %v", err)
	}
	msg, _, err := responder.Respond(initiatorPub)
	if err != nil {
		t.Fatalf("responder Respond: %v", err)
	}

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
				_, err := initiator.Finish(msg[:len(msg)-1])
				return err
			},
		},
		{
			name: "Finish long responder message",
			call: func() error {
				_, err := initiator.Finish(appendByte(msg, 0))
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

// TestHandshakeDeriveSecretKnownAnswer checks the internal implementation's
// HKDF schedule against a direct RFC 5869 construction.
func TestHandshakeDeriveSecretKnownAnswer(t *testing.T) {
	x25519SS := bytes.Repeat([]byte{0x11}, 32)
	mlkemSS := bytes.Repeat([]byte{0x22}, 32)
	transcript := bytes.Repeat([]byte{0x33}, 32)

	got, err := handshakeDeriveSecret(x25519SS, mlkemSS, transcript)
	if err != nil {
		t.Fatalf("handshakeDeriveSecret: %v", err)
	}
	if len(got) != 64 {
		t.Fatalf("derived secret length = %d, want 64", len(got))
	}

	want := handshakeDeriveSecretRFC5869(x25519SS, mlkemSS, transcript)
	if !bytes.Equal(got, want) {
		t.Fatalf("derived secret mismatch:\n got = %x\nwant = %x", got, want)
	}
}

func handshakeDeriveSecretRFC5869(x25519SS, mlkemSS, transcript []byte) []byte {
	prkClassical := rfc5869Extract(transcript, x25519SS)
	prkPQC := rfc5869Extract(transcript, mlkemSS)
	combined := make([]byte, 0, len(prkClassical)+len(prkPQC))
	combined = append(combined, prkClassical...)
	combined = append(combined, prkPQC...)
	prkCombined := rfc5869Extract(transcript, combined)
	return rfc5869Expand(prkCombined, []byte("smip-mwp-kex-v1"), 64)
}

func rfc5869Extract(salt, ikm []byte) []byte {
	mac := hmac.New(sha256.New, salt)
	mac.Write(ikm)
	return mac.Sum(nil)
}

func rfc5869Expand(prk, info []byte, length int) []byte {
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

func appendByte(b []byte, v byte) []byte {
	out := make([]byte, len(b)+1)
	copy(out, b)
	out[len(b)] = v
	return out
}
