package main

import (
	"encoding/binary"
	"errors"
	"io"
	"net/netip"
)

var proxySig = []byte("\r\n\r\n\x00\r\nQUIT\n")

// readProxyV2 reads a PROXY protocol v2 header and returns the source address
// and the TLS client certificate CN (PP2_TYPE_SSL 0x20 / PP2_SUBTYPE_SSL_CN 0x22).
func readProxyV2(r io.Reader) (src, cn string, err error) {
	var h [16]byte
	if _, err = io.ReadFull(r, h[:]); err != nil {
		return
	}
	if string(h[:12]) != string(proxySig) || h[12] != 0x21 { // version 2, command PROXY
		return "", "", errors.New("not a PROXY v2 header")
	}
	body := make([]byte, binary.BigEndian.Uint16(h[14:]))
	if _, err = io.ReadFull(r, body); err != nil {
		return
	}
	var ipLen int
	switch h[13] >> 4 {
	case 1:
		ipLen = 4
	case 2:
		ipLen = 16
	default:
		return "", "", errors.New("unsupported address family")
	}
	addrLen := 2*ipLen + 4
	if len(body) < addrLen {
		return "", "", errors.New("short address block")
	}
	ip, _ := netip.AddrFromSlice(body[:ipLen])
	src = netip.AddrPortFrom(ip, binary.BigEndian.Uint16(body[2*ipLen:])).String()

	ssl, err := findTLV(body[addrLen:], 0x20)
	if err != nil {
		return "", "", err
	}
	// client flags (1 byte) + verify result (4 bytes, 0 = verified) + sub-TLVs
	if len(ssl) < 5 || binary.BigEndian.Uint32(ssl[1:5]) != 0 {
		return "", "", errors.New("no verified client certificate")
	}
	v, err := findTLV(ssl[5:], 0x22)
	if err != nil {
		return "", "", err
	}
	if len(v) == 0 {
		return "", "", errors.New("no client CN")
	}
	return src, string(v), nil
}

// findTLV returns the value of the first TLV of type t, or nil if absent.
func findTLV(b []byte, t byte) ([]byte, error) {
	for len(b) > 0 {
		if len(b) < 3 {
			return nil, errors.New("truncated TLV")
		}
		n := int(binary.BigEndian.Uint16(b[1:3]))
		if len(b) < 3+n {
			return nil, errors.New("truncated TLV value")
		}
		if b[0] == t {
			return b[3 : 3+n], nil
		}
		b = b[3+n:]
	}
	return nil, nil
}
