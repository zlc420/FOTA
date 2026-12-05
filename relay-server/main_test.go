package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const (
	testRoomTokenA = "room-token-secret-1234567890"
	testRoomTokenB = "wrong-token-secret-0987654321"
	testDevAuth1   = "device-auth-secret-win1-123456"
	testDevAuth2   = "device-auth-secret-and1-123456"
	testDevAuth3   = "device-auth-secret-fast-123456"
	testDevAuthBad = "device-auth-secret-evil-999999"
)

func newTestHub(t *testing.T, cfg HubConfig) *Hub {
	t.Helper()
	h, err := NewHub(cfg)
	if err != nil {
		t.Fatalf("NewHub failed: %v", err)
	}
	return h
}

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

func expectPolicyViolationClose(t *testing.T, conn *websocket.Conn) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, _, err := conn.Read(ctx)
	if err == nil {
		t.Fatalf("expected connection to be closed with policy violation")
	}
	status := websocket.CloseStatus(err)
	if status != websocket.StatusPolicyViolation {
		t.Fatalf("expected CloseStatus 1008 (PolicyViolation), got %v (err=%v)", status, err)
	}
}

func TestHealthzAndSafeStartupValidation(t *testing.T) {
	srv := httptest.NewServer(newMux(newTestHub(t, DefaultHubConfig())))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/healthz")
	if err != nil {
		t.Fatalf("GET /healthz failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}

	// Partial TLS config must fail.
	if err := validateServerRuntimeConfig(ServerRuntimeConfig{
		ListenAddr:  ":8080",
		TLSCertFile: "/tmp/cert.pem",
	}); err == nil {
		t.Fatalf("expected partial TLS config to fail")
	}

	// Non-loopback plaintext without ALLOW_INSECURE_WS must fail.
	if err := validateServerRuntimeConfig(ServerRuntimeConfig{
		ListenAddr: "0.0.0.0:8080",
	}); err == nil {
		t.Fatalf("expected public plaintext bind to fail by default")
	}

	// Loopback plaintext succeeds.
	if err := validateServerRuntimeConfig(ServerRuntimeConfig{
		ListenAddr: "127.0.0.1:8080",
	}); err != nil {
		t.Fatalf("expected loopback bind to succeed, got %v", err)
	}
}

func TestRejectsQueryCredentialsAndCrossOrigin(t *testing.T) {
	srv := httptest.NewServer(newMux(newTestHub(t, DefaultHubConfig())))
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

	// Cross-origin browser request must be rejected by default Origin verification.
	cleanURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"
	_, originResp, originErr := websocket.Dial(ctx, cleanURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"Origin": []string{"https://evil.example.com"}},
	})
	if originErr == nil {
		t.Fatalf("expected cross-origin browser handshake to be rejected")
	}
	if originResp != nil && originResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for cross-origin, got %d", originResp.StatusCode)
	}
}

func TestTwoRoomsIsolationAndPersistentAdmissionAcrossEmptyAndRestart(t *testing.T) {
	stateFile := filepath.Join(t.TempDir(), "relay-state.json")
	cfg := DefaultHubConfig()
	cfg.StateFilePath = stateFile

	hub1 := newTestHub(t, cfg)
	srv1 := httptest.NewServer(newMux(hub1))

	// Room A & Room B isolated: message in Room A never reaches Room B.
	a1 := dialAuthedWS(t, srv1.URL, "room-alpha", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	_ = readEnvelope(t, a1)
	b1 := dialAuthedWS(t, srv1.URL, "room-beta", testRoomTokenB, "and-1", testDevAuth2, "Android", "android")
	_ = readEnvelope(t, b1)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	relayMsg, _ := json.Marshal(Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		Payload:         json.RawMessage(`{"data":"only-alpha"}`),
	})
	if err := a1.Write(ctx, websocket.MessageText, relayMsg); err != nil {
		t.Fatalf("write failed: %v", err)
	}

	// Empty Room A completely, then close server 1 and restart hub2 from stateFile.
	_ = a1.Close(websocket.StatusNormalClosure, "bye")
	_ = b1.Close(websocket.StatusNormalClosure, "bye")
	srv1.Close()

	hub2 := newTestHub(t, cfg)
	srv2 := httptest.NewServer(newMux(hub2))
	defer srv2.Close()

	// Attacker tries to claim emptied room-alpha with a different roomToken after restart -> 1008!
	badRoom := dialAuthedWS(t, srv2.URL, "room-alpha", testRoomTokenB, "evil-dev", testDevAuthBad, "Evil", "windows")
	defer badRoom.CloseNow()
	expectPolicyViolationClose(t, badRoom)

	// Attacker knows roomTokenA, tries to impersonate offline win-1 with wrong deviceAuth -> 1008!
	badDev := dialAuthedWS(t, srv2.URL, "room-alpha", testRoomTokenA, "win-1", testDevAuthBad, "EvilWin", "windows")
	defer badDev.CloseNow()
	expectPolicyViolationClose(t, badDev)

	// Legitimate win-1 reconnects after restart -> succeeds!
	goodWin := dialAuthedWS(t, srv2.URL, "room-alpha", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer goodWin.CloseNow()
	env := readEnvelope(t, goodWin)
	if env.Type != "peers" || len(env.Peers) != 1 {
		t.Fatalf("expected legitimate reconnect to succeed, got %+v", env)
	}
}

func TestRevokeAndPreAuthConcurrencyLimit(t *testing.T) {
	cfg := DefaultHubConfig()
	cfg.MaxPendingAuth = 1
	cfg.AuthTimeout = 500 * time.Millisecond
	srv := httptest.NewServer(newMux(newTestHub(t, cfg)))
	defer srv.Close()

	// Hold the single pending-auth slot without sending auth frame yet.
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	stalledAuth, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("dial stalledAuth failed: %v", err)
	}
	defer stalledAuth.CloseNow()

	// Second concurrent unauthenticated dial must be rejected with 503 immediately.
	_, resp, err2 := websocket.Dial(ctx, wsURL, nil)
	if err2 == nil {
		t.Fatalf("expected pending auth overflow to be rejected")
	}
	if resp != nil && resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503, got %d", resp.StatusCode)
	}
	stalledAuth.CloseNow()
	time.Sleep(50 * time.Millisecond)

	// Member revocation prevents reconnect.
	c1 := dialAuthedWS(t, srv.URL, "room-revoke", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer c1.CloseNow()
	_ = readEnvelope(t, c1)

	c2 := dialAuthedWS(t, srv.URL, "room-revoke", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer c2.CloseNow()
	_ = readEnvelope(t, c1)
	_ = readEnvelope(t, c2)

	revMsg, _ := json.Marshal(Envelope{
		Type:            "revoke",
		ProtocolVersion: protocolVersion,
		RevokeDeviceID:  "and-1",
	})
	_ = c1.Write(ctx, websocket.MessageText, revMsg)
	_ = readEnvelope(t, c1) // updated peers=1 after and-1 kicked

	// Revoked device tries to rejoin -> 1008 PolicyViolation
	c2Retry := dialAuthedWS(t, srv.URL, "room-revoke", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer c2Retry.CloseNow()
	expectPolicyViolationClose(t, c2Retry)
}

func TestOversizedFrameRejected(t *testing.T) {
	cfg := DefaultHubConfig()
	cfg.MaxMessageBytes = 1024
	srv := httptest.NewServer(newMux(newTestHub(t, cfg)))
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

func TestSlowConsumerDeterministicallyIsolatedWithoutDisconnectingFastPeer(t *testing.T) {
	blockSlow := make(chan struct{})
	defer close(blockSlow)

	cfg := DefaultHubConfig()
	cfg.SendQueueSize = 8
	cfg.SendQueueMaxBytes = 8 * 1024
	cfg.WriteTimeout = 2 * time.Second
	cfg.onBeforeWrite = func(ctx context.Context, deviceID string) {
		if deviceID == "slow-1" {
			select {
			case <-blockSlow:
			case <-ctx.Done():
			}
		}
	}

	srv := httptest.NewServer(newMux(newTestHub(t, cfg)))
	defer srv.Close()

	sender := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer sender.CloseNow()
	_ = readEnvelope(t, sender)

	fast := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "fast-1", testDevAuth3, "FastPhone", "android")
	defer fast.CloseNow()
	_ = readEnvelope(t, sender) // peers=2
	_ = readEnvelope(t, fast)   // peers=2

	const totalRelays = 14
	fastRelays := make(chan Envelope, totalRelays)
	fastErr := make(chan error, 1)
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		count := 0
		for count < totalRelays {
			rctx, rcancel := context.WithTimeout(context.Background(), 4*time.Second)
			_, data, err := fast.Read(rctx)
			rcancel()
			if err != nil {
				fastErr <- err
				return
			}
			var env Envelope
			if err := json.Unmarshal(data, &env); err != nil {
				fastErr <- err
				return
			}
			if env.Type == "relay" {
				fastRelays <- env
				count++
			}
		}
	}()

	slow := dialAuthedWS(t, srv.URL, "pair-room-3", testRoomTokenA, "slow-1", testDevAuth2, "SlowPhone", "android")
	defer slow.CloseNow()
	_ = readEnvelope(t, sender) // peers=3

	dctx, dcancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer dcancel()

	payload := `{"blob":"` + strings.Repeat("X", 256) + `"}`
	for i := 0; i < totalRelays; i++ {
		msg, _ := json.Marshal(Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			Payload:         json.RawMessage(payload),
		})
		if err := sender.Write(dctx, websocket.MessageText, msg); err != nil {
			t.Fatalf("sender write %d failed: %v", i, err)
		}
		// 1ms pacing ensures normal consumer drains smoothly while blocked `slow-1` deterministically overflows SendQueueSize=8.
		time.Sleep(1 * time.Millisecond)
	}

	wg.Wait()
	select {
	case err := <-fastErr:
		t.Fatalf("fast peer failed unexpectedly: %v", err)
	default:
	}
	if len(fastRelays) != totalRelays {
		t.Fatalf("expected %d relays on fast peer, got %d", totalRelays, len(fastRelays))
	}

	// Verify `slow-1` connection was terminated on its own lifecycle and evicted from room peers.
	sctx, scancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer scancel()
	if _, _, err := slow.Read(sctx); err == nil {
		t.Fatalf("expected stalled slow-1 connection to be closed")
	}

	deadline := time.Now().Add(2 * time.Second)
	evicted := false
	for time.Now().Before(deadline) {
		rctx, rcancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		_, data, err := sender.Read(rctx)
		rcancel()
		if err != nil {
			break
		}
		var env Envelope
		if json.Unmarshal(data, &env) == nil && env.Type == "peers" && len(env.Peers) == 2 {
			evicted = true
			break
		}
	}
	if !evicted {
		t.Fatalf("expected slow consumer to be evicted so room peers drop back to 2")
	}
}

func TestUnwritableStateFileFailsRegistrationAndUnicodeDeviceNameAllowed(t *testing.T) {
	blockerFile := filepath.Join(t.TempDir(), "not-a-dir")
	unwritableCfg := DefaultHubConfig()
	unwritableCfg.StateFilePath = filepath.Join(blockerFile, "relay-state.json")
	hubBad := newTestHub(t, unwritableCfg)
	// Replace parent path with a regular file after startup so runtime persistence fails.
	if err := os.WriteFile(blockerFile, []byte("x"), 0o600); err != nil {
		t.Fatalf("create blocker file failed: %v", err)
	}
	srvBad := httptest.NewServer(newMux(hubBad))
	defer srvBad.Close()

	cFail := dialAuthedWS(t, srvBad.URL, "room-unwritable", testRoomTokenA, "win-1", testDevAuth1, "WinPC", "windows")
	defer cFail.CloseNow()
	expectPolicyViolationClose(t, cFail)

	hubBad.mu.RLock()
	_, regExists := hubBad.registry["room-unwritable"]
	_, sessExists := hubBad.sessions["room-unwritable"]
	hubBad.mu.RUnlock()
	if regExists || sessExists {
		t.Fatalf("expected failed state persistence to roll back registry and session")
	}

	// Verify 30-character Chinese deviceName (30 runes, 90 UTF-8 bytes) is accepted, while 65 runes is rejected.
	srvOk := httptest.NewServer(newMux(newTestHub(t, DefaultHubConfig())))
	defer srvOk.Close()

	chineseName30 := strings.Repeat("隔空传", 10) // 30 runes, 90 bytes
	cOk := dialAuthedWS(t, srvOk.URL, "room-utf8", testRoomTokenA, "win-utf8", testDevAuth1, chineseName30, "windows")
	defer cOk.CloseNow()
	env := readEnvelope(t, cOk)
	if env.Type != "peers" || len(env.Peers) != 1 || env.Peers[0].DeviceName != chineseName30 {
		t.Fatalf("expected 30-rune Chinese deviceName to succeed, got %+v", env)
	}

	tooLong65 := strings.Repeat("测", 65)
	cTooLong := dialAuthedWS(t, srvOk.URL, "room-utf8", testRoomTokenA, "and-utf8", testDevAuth2, tooLong65, "android")
	defer cTooLong.CloseNow()
	expectPolicyViolationClose(t, cTooLong)
}

