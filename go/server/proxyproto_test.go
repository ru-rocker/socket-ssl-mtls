package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func tlv(t byte, v []byte) []byte {
	return append(binary.BigEndian.AppendUint16([]byte{t}, uint16(len(v))), v...)
}

func header(verify byte, cn string) []byte {
	ssl := append([]byte{0x07, 0, 0, 0, verify}, tlv(0x22, []byte(cn))...)
	body := append([]byte{10, 0, 0, 1, 10, 0, 0, 2, 0x30, 0x39, 0x24, 0xe3}, tlv(0x20, ssl)...)
	h := append(append([]byte{}, proxySig...), 0x21, 0x11)
	return append(binary.BigEndian.AppendUint16(h, uint16(len(body))), body...)
}

func TestReadProxyV2(t *testing.T) {
	r := bytes.NewReader(append(header(0, "service-a"), "hello"...))
	src, cn, err := readProxyV2(r)
	if err != nil || src != "10.0.0.1:12345" || cn != "service-a" {
		t.Fatalf("src=%q cn=%q err=%v", src, cn, err)
	}
	if r.Len() != len("hello") {
		t.Fatalf("consumed payload: %d bytes left", r.Len())
	}
	full := header(0, "service-a")
	for name, b := range map[string][]byte{
		"unverified": header(1, "service-a"),
		"empty cn":   header(0, ""),
		"truncated":  full[:len(full)-2],
		"plain text": []byte("hello there, not a header\n"),
	} {
		if _, _, err := readProxyV2(bytes.NewReader(b)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
