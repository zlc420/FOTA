package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const (
	testRoomTokenA = "room-token-secret-1234567890"
	testRoomTokenB = "wrong-token-secret-0987654321"
	testDevAuth1   = "device-auth-secret-win1-123456"
	testDevAuth2   = "device-auth-secret-and1-123456"
	testDevAuthBad = "device-auth-secret-evil-999999"
)

func dialAuthedWS(
	t *testing.T,
	httpURL string,
	roomID, roomToken, deviceID, deviceAuth, deviceName, platform string,
) *websocket.Conn {
	t.Helper()
	wsURL := "ws" + strings.TrimPrefix(httpURL, "http") + "/ws"
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial failed: %v", err)
	}

	authBytes, _ := json.Marshal(Envelope{
		Type:            "auth",
		ProtocolVersion: protocolVersion,
		RoomID:          roomID,
		RoomToken:       roomToken,
		DeviceID:        deviceID,
		DeviceAuth:      deviceAuth,
		DeviceName:      deviceName,
		Platform:        platform,
	})
	if err := conn.Write(ctx, websocket.MessageText, authBytes); err != nil {
		t.Fatalf("write auth failed: %v", err)
	}
	return conn
}

func readEnvelope(t *testing.T, conn *websocket.Conn) Envelope {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	_, data, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("read failed: %v", err)
	}
	var env Envelope
	if err := json.Unmarshal(data, &env); err != nil {
		t.Fatalf("unmarshal failed: %v", err)
	}
	return env
}

func TestHealthz(t *testing.T) {
	srv := httptest.NewServer(newMux(NewHub(DefaultHubConfig())))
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

func TestRejectsQueryCredentials(t *testing.T) {
	srv := httptest.NewServer(newMux(NewHub(DefaultHubConfig())))
	defer srv.Close()

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws?room=pair1&deviceId=win1"
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	_, resp, err := websocket.Dial(ctx, wsURL, nil)
	if err == nil {
		t.Fatalf("expected query-string auth to be rejected")
	}
	if resp != nil && resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d", resp.StatusCode)
	}
}

func TestAuthenticatedRelayAndRoomIsolation(t *testing.T) {
	srv := httptest.NewServer(newMux(NewHub(DefaultHubConfig())))
	defer srv.Close()

	c1 := dialAuthedWS(t, srv.URL, "pair-room-1", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer c1.CloseNow()

	env := readEnvelope(t, c1)
	if env.Type != "peers" || len(env.Peers) != 1 {
		t.Fatalf("expected 1 peer, got %+v", env)
	}

	// Wrong roomToken must be rejected.
	badRoom := dialAuthedWS(t, srv.URL, "pair-room-1", testRoomTokenB, "and-bad", testDevAuth2, "BadPhone", "android")
	defer badRoom.CloseNow()
	ctxBad, cancelBad := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancelBad()
	if _, _, err := badRoom.Read(ctxBad); err == nil {
		t.Fatalf("expected wrong roomToken to be disconnected")
	}

	// Same deviceId with wrong deviceAuth must be rejected (no hijacking).
	hijacker := dialAuthedWS(t, srv.URL, "pair-room-1", testRoomTokenA, "win-1", testDevAuthBad, "EvilPC", "windows")
	defer hijacker.CloseNow()
	ctxHijack, cancelHijack := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancelHijack()
	if _, _, err := hijacker.Read(ctxHijack); err == nil {
		t.Fatalf("expected device hijack with mismatched deviceAuth to be rejected")
	}

	// Valid second device joins and receives relay.
	c2 := dialAuthedWS(t, srv.URL, "pair-room-1", testRoomTokenA, "and-1", testDevAuth2, "AndroidPhone", "android")
	defer c2.CloseNow()

	env1 := readEnvelope(t, c1)
	env2 := readEnvelope(t, c2)
	if len(env1.Peers) != 2 || len(env2.Peers) != 2 {
		t.Fatalf("expected 2 peers on both clients, got %+v and %+v", env1, env2)
	}

	relayBytes, _ := json.Marshal(Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		Payload:         json.RawMessage(`{"ciphertext":"abc"}`),
	})
	ctxSend, cancelSend := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancelSend()
	if err := c1.Write(ctxSend, websocket.MessageText, relayBytes); err != nil {
		t.Fatalf("relay write failed: %v", err)
	}

	received := readEnvelope(t, c2)
	if received.Type != "relay" || received.FromDeviceID != "win-1" || string(received.Payload) != `{"ciphertext":"abc"}` {
		t.Fatalf("unexpected relay envelope: %+v", received)
	}
}

func TestOversizedFrameRejected(t *testing.T) {
	cfg := DefaultHubConfig()
	cfg.MaxMessageBytes = 1024
	srv := httptest.NewServer(newMux(NewHub(cfg)))
	defer srv.Close()

	c1 := dialAuthedWS(t, srv.URL, "pair-room-2", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer c1.CloseNow()
	_ = readEnvelope(t, c1)

	oversized := strings.Repeat("A", 2048)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = c1.Write(ctx, websocket.MessageText, []byte(oversized))

	if _, _, err := c1.Read(ctx); err == nil {
		t.Fatalf("expected oversized frame to close connection")
	}
}

func TestSlowConsumerDoesNotBlockFastPeer(t *testing.T) {
	cfg := DefaultHubConfig()
	cfg.SendQueueSize = 2
	cfg.WriteTimeout = 200 * time.Millisecond
	srv := httptest.NewServer(newMux(NewHub(cfg)))
	defer srv.Close()

	sender := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer sender.CloseNow()
	_ = readEnvelope(t, sender)

	slow := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "slow-1", testDevAuth2, "SlowPhone", "android")
	defer slow.CloseNow()
	_ = readEnvelope(t, sender) // peers=2

	fast := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "fast-1", "device-auth-secret-fast-123456", "FastPhone", "android")
	defer fast.CloseNow()
	_ = readEnvelope(t, sender) // peers=3
	_ = readEnvelope(t, fast)   // peers=3

	// Never read from `slow`; blast messages to room and ensure `fast` receives them promptly.
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	const count = 8
	for i := 0; i < count; i++ {
		msg, _ := json.Marshal(Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			Payload:         json.RawMessage(`{"seq":1}`),
		})
		if err := sender.Write(ctx, websocket.MessageText, msg); err != nil {
			t.Fatalf("sender write %d failed: %v", i, err)
		}
	}

	receivedRelays := 0
	for receivedRelays < count {
		env := readEnvelope(t, fast)
		if env.Type == "relay" {
			receivedRelays++
		}
	}
}
