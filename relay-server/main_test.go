package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func dialTestWS(t *testing.T, url string) (net.Conn, *bufio.Reader) {
	t.Helper()
	addr := strings.TrimPrefix(url, "http://")
	slash := strings.Index(addr, "/")
	host := addr[:slash]
	path := addr[slash:]

	conn, err := net.DialTimeout("tcp", host, 2*time.Second)
	if err != nil {
		t.Fatalf("dial failed: %v", err)
	}

	req := "GET " + path + " HTTP/1.1\r\n" +
		"Host: " + host + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write handshake failed: %v", err)
	}

	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("read handshake failed: %v", err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		t.Fatalf("expected 101, got %d", resp.StatusCode)
	}
	return conn, br
}

func writeMaskedTextFrame(t *testing.T, conn net.Conn, data []byte) {
	t.Helper()
	mask := [4]byte{0x12, 0x34, 0x56, 0x78}
	hdr := []byte{0x81}
	switch {
	case len(data) <= 125:
		hdr = append(hdr, 0x80|byte(len(data)))
	default:
		hdr = append(hdr, 0x80|126, byte(len(data)>>8), byte(len(data)))
	}
	hdr = append(hdr, mask[:]...)
	masked := make([]byte, len(data))
	for i, b := range data {
		masked[i] = b ^ mask[i%4]
	}
	if _, err := conn.Write(append(hdr, masked...)); err != nil {
		t.Fatalf("write frame failed: %v", err)
	}
}

func readServerEnvelope(t *testing.T, conn net.Conn, br *bufio.Reader) Envelope {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	var hdr [2]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil {
		t.Fatalf("read frame header failed: %v", err)
	}
	length := uint64(hdr[1] & 0x7F)
	if length == 126 {
		var ext [2]byte
		if _, err := io.ReadFull(br, ext[:]); err != nil {
			t.Fatalf("read ext length failed: %v", err)
		}
		length = uint64(binary.BigEndian.Uint16(ext[:]))
	}
	payload := make([]byte, length)
	if _, err := io.ReadFull(br, payload); err != nil {
		t.Fatalf("read frame payload failed: %v", err)
	}
	var env Envelope
	if err := json.Unmarshal(payload, &env); err != nil {
		t.Fatalf("unmarshal envelope failed: %v", err)
	}
	return env
}

func TestHealthz(t *testing.T) {
	srv := httptest.NewServer(newMux(NewHub()))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/healthz")
	if err != nil {
		t.Fatalf("GET /healthz failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
}

func TestWebSocketRelayBetweenTwoDevices(t *testing.T) {
	srv := httptest.NewServer(newMux(NewHub()))
	defer srv.Close()

	c1, br1 := dialTestWS(t, srv.URL+"/ws?room=pair1&deviceId=win1&deviceName=WinPC&platform=windows")
	defer c1.Close()

	// Device 1 receives initial peers list (1 peer).
	env := readServerEnvelope(t, c1, br1)
	if env.Type != "peers" || len(env.Peers) != 1 {
		t.Fatalf("expected 1 peer, got %+v", env)
	}

	c2, br2 := dialTestWS(t, srv.URL+"/ws?room=pair1&deviceId=and1&deviceName=AndroidPhone&platform=android")
	defer c2.Close()

	// Both devices receive updated peers list (2 peers).
	env1 := readServerEnvelope(t, c1, br1)
	env2 := readServerEnvelope(t, c2, br2)
	if env1.Type != "peers" || len(env1.Peers) != 2 || env2.Type != "peers" || len(env2.Peers) != 2 {
		t.Fatalf("expected 2 peers on both clients, got %+v and %+v", env1, env2)
	}

	// Device 1 relays an encrypted payload to Device 2.
	relayMsg := Envelope{
		Type:           "relay",
		TargetDeviceID: "and1",
		Payload:        json.RawMessage(`{"text":"hello-fota"}`),
	}
	raw, _ := json.Marshal(relayMsg)
	writeMaskedTextFrame(t, c1, raw)

	received := readServerEnvelope(t, c2, br2)
	if received.Type != "relay" || received.FromDeviceID != "win1" {
		t.Fatalf("unexpected relayed message: %+v", received)
	}
	if string(received.Payload) != `{"text":"hello-fota"}` {
		t.Fatalf("unexpected payload: %s", string(received.Payload))
	}
}
