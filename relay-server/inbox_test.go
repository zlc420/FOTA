package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func sendEnvelope(t *testing.T, conn *websocket.Conn, env Envelope) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	raw, err := json.Marshal(env)
	if err != nil {
		t.Fatalf("marshal envelope: %v", err)
	}
	if err := conn.Write(ctx, websocket.MessageText, raw); err != nil {
		t.Fatalf("write envelope %s: %v", env.Type, err)
	}
}

func readUntilType(t *testing.T, conn *websocket.Conn, wantType string) Envelope {
	t.Helper()
	for i := 0; i < 20; i++ {
		env := readEnvelope(t, conn)
		if env.Type == wantType {
			return env
		}
	}
	t.Fatalf("did not receive envelope type %q", wantType)
	return Envelope{}
}

func TestInboxOnlineVsOfflineFIFOAtLeastOnceAndAck(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 9, 1, 10, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	// Both devices join room once so both are registered members.
	a := dialAuthedWS(t, srv.URL, "room-inbox", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a.CloseNow()
	_ = readEnvelope(t, a) // peers=1

	b := dialAuthedWS(t, srv.URL, "room-inbox", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readEnvelope(t, a) // peers=2
	_ = readEnvelope(t, b) // peers=2

	// While B is online, storeIfOffline=true forwards real-time as "relay" (NOT stored).
	sendEnvelope(t, a, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		StoreIfOffline:  true,
		InboxID:         "msg-online-1",
		Payload:         json.RawMessage(`{"ciphertext":"live-1"}`),
	})
	liveEnv := readEnvelope(t, b)
	if liveEnv.Type != "relay" || string(liveEnv.Payload) != `{"ciphertext":"live-1"}` {
		t.Fatalf("expected live relay, got %+v", liveEnv)
	}

	// Disconnect B and wait for peers=1 on A so we know unregister completed deterministically.
	_ = b.Close(websocket.StatusNormalClosure, "offline")
	peersAfterLeave := readUntilType(t, a, "peers")
	if len(peersAfterLeave.Peers) != 1 {
		t.Fatalf("expected 1 peer after B leaves, got %d", len(peersAfterLeave.Peers))
	}

	// Send 2 offline messages to B.
	for i := 1; i <= 2; i++ {
		clk.Advance(time.Minute)
		sendEnvelope(t, a, Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			TargetDeviceID:  "and-1",
			StoreIfOffline:  true,
			InboxID:         fmt.Sprintf("inbox-00%d", i),
			Payload:         json.RawMessage(fmt.Sprintf(`{"cipher":"c%d"}`, i)),
		})
		ack := readEnvelope(t, a)
		if ack.Type != "inbox_stored" || ack.InboxID != fmt.Sprintf("inbox-00%d", i) || ack.TargetDeviceID != "and-1" {
			t.Fatalf("expected inbox_stored for item %d, got %+v", i, ack)
		}
	}

	// Sending to a non-member returns inbox_rejected with error=not_member.
	sendEnvelope(t, a, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "ghost-9",
		StoreIfOffline:  true,
		InboxID:         "inbox-ghost",
		Payload:         json.RawMessage(`{"cipher":"x"}`),
	})
	rej := readEnvelope(t, a)
	if rej.Type != "inbox_rejected" || rej.InboxID != "inbox-ghost" || rej.Error != "not_member" {
		t.Fatalf("expected inbox_rejected not_member, got %+v", rej)
	}

	// Reconnect B: receives peers first, then inbox items in FIFO order.
	b2 := dialAuthedWS(t, srv.URL, "room-inbox", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readUntilType(t, a, "peers")
	_ = readEnvelope(t, b2) // peers

	in1 := readEnvelope(t, b2)
	in2 := readEnvelope(t, b2)
	if in1.Type != "inbox" || in1.InboxID != "inbox-001" || in1.FromDeviceID != "win-1" || in1.TargetDeviceID != "and-1" || in1.StoredAt == "" || string(in1.Payload) != `{"cipher":"c1"}` {
		t.Fatalf("unexpected first inbox item: %+v", in1)
	}
	if in2.Type != "inbox" || in2.InboxID != "inbox-002" || string(in2.Payload) != `{"cipher":"c2"}` {
		t.Fatalf("unexpected second inbox item: %+v", in2)
	}

	// Ack only inbox-001, leave inbox-002 unacked, then reconnect B.
	sendEnvelope(t, b2, Envelope{
		Type:            "inbox_ack",
		ProtocolVersion: protocolVersion,
		InboxID:         "inbox-001",
	})
	// Send a relay from B2 to A to ensure server has processed the preceding inbox_ack frame in order.
	sendEnvelope(t, b2, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "win-1",
		Payload:         json.RawMessage(`{"sync":1}`),
	})
	_ = readUntilType(t, a, "relay")

	_ = b2.Close(websocket.StatusNormalClosure, "reconnect")
	_ = readUntilType(t, a, "peers")

	// Reconnect B3: only inbox-002 should be redelivered!
	b3 := dialAuthedWS(t, srv.URL, "room-inbox", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer b3.CloseNow()
	_ = readUntilType(t, a, "peers")
	_ = readEnvelope(t, b3) // peers

	redel := readEnvelope(t, b3)
	if redel.Type != "inbox" || redel.InboxID != "inbox-002" {
		t.Fatalf("expected only inbox-002 redelivered, got %+v", redel)
	}

	// Ack inbox-002 and verify store is empty.
	sendEnvelope(t, b3, Envelope{
		Type:            "inbox_ack",
		ProtocolVersion: protocolVersion,
		InboxID:         "inbox-002",
	})
	sendEnvelope(t, b3, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "win-1",
		Payload:         json.RawMessage(`{"sync":2}`),
	})
	_ = readUntilType(t, a, "relay")

	if rem := hub.inbox.Snapshot("room-inbox", "and-1"); len(rem) != 0 {
		t.Fatalf("expected empty inbox after all acks, got %d", len(rem))
	}
}

func TestInboxQuotasTTLRevokePurgeAndPersistence(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC))
	dir := t.TempDir()
	stateFile := filepath.Join(dir, "relay-state.json")
	inboxFile := filepath.Join(dir, "inbox-state.json")

	makeCfg := func() HubConfig {
		cfg := DefaultHubConfig()
		cfg.now = clk.Now
		cfg.StateFilePath = stateFile
		cfg.InboxStateFile = inboxFile
		cfg.InboxTTL = 72 * time.Hour
		cfg.InboxCleanupInterval = 1 * time.Hour
		cfg.InboxMaxItemsPerRecipient = 3
		cfg.InboxMaxBytesPerRecipient = 200
		cfg.InboxMaxGlobalBytes = 250
		return cfg
	}

	hub1 := newTestHub(t, makeCfg())
	srv1 := httptest.NewServer(newMux(hub1))

	a := dialAuthedWS(t, srv1.URL, "room-q", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	_ = readEnvelope(t, a)
	b := dialAuthedWS(t, srv1.URL, "room-q", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)
	c := dialAuthedWS(t, srv1.URL, "room-q", testRoomTokenA, "mac-1", testDevAuth3, "Mac", "macos")
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)
	_ = readEnvelope(t, c)

	// Disconnect C first, let B store a message for C, then disconnect B.
	_ = c.Close(websocket.StatusNormalClosure, "bye")
	_ = readUntilType(t, a, "peers")
	_ = readUntilType(t, b, "peers")

	sendEnvelope(t, b, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "mac-1",
		StoreIfOffline:  true,
		InboxID:         "from-b-to-c",
		Payload:         json.RawMessage(`{"d":"fromB"}`),
	})
	ackBC := readEnvelope(t, b)
	if ackBC.Type != "inbox_stored" {
		t.Fatalf("expected inbox_stored from B to C, got %+v", ackBC)
	}

	_ = b.Close(websocket.StatusNormalClosure, "bye")
	_ = readUntilType(t, a, "peers")

	// Single item > 64KiB rejected with quota.
	sendEnvelope(t, a, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		StoreIfOffline:  true,
		InboxID:         "too-big-item",
		Payload:         json.RawMessage(`{"b":"` + strings.Repeat("Z", 64*1024) + `"}`),
	})
	rejBig := readEnvelope(t, a)
	if rejBig.Type != "inbox_rejected" || rejBig.Error != "quota" {
		t.Fatalf("expected quota rejection for >64KiB item, got %+v", rejBig)
	}

	// Store 3 items for B (hits maxItems=3), 4th rejected with quota.
	for i := 1; i <= 3; i++ {
		sendEnvelope(t, a, Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			TargetDeviceID:  "and-1",
			StoreIfOffline:  true,
			InboxID:         fmt.Sprintf("q-item-%d", i),
			Payload:         json.RawMessage(fmt.Sprintf(`{"n":%d}`, i)),
		})
		ack := readEnvelope(t, a)
		if ack.Type != "inbox_stored" {
			t.Fatalf("item %d expected inbox_stored, got %+v", i, ack)
		}
	}
	sendEnvelope(t, a, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		StoreIfOffline:  true,
		InboxID:         "q-item-4",
		Payload:         json.RawMessage(`{"n":4}`),
	})
	rej4 := readEnvelope(t, a)
	if rej4.Type != "inbox_rejected" || rej4.Error != "quota" {
		t.Fatalf("expected quota rejection on 4th item, got %+v", rej4)
	}

	// Restart hub from persisted state (Close flushes dirty inbox) and verify mode 0600 & survival.
	_ = a.Close(websocket.StatusNormalClosure, "restart")
	srv1.Close()
	hub1.Close()

	fi, err := os.Stat(inboxFile)
	if err != nil {
		t.Fatalf("stat inbox file: %v", err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected inbox file mode 0600, got %o", fi.Mode().Perm())
	}

	hub2 := newTestHub(t, makeCfg())
	defer hub2.Close()
	srv2 := httptest.NewServer(newMux(hub2))
	defer srv2.Close()

	if got := hub2.inbox.Snapshot("room-q", "and-1"); len(got) != 3 {
		t.Fatalf("expected 3 persisted items for and-1, got %d", len(got))
	}
	if got := hub2.inbox.Snapshot("room-q", "mac-1"); len(got) != 1 {
		t.Fatalf("expected 1 persisted item for mac-1, got %d", len(got))
	}

	// Revoking and-1 must purge BOTH and-1's inbox AND items sent by and-1 to mac-1!
	a2 := dialAuthedWS(t, srv2.URL, "room-q", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a2.CloseNow()
	_ = readEnvelope(t, a2)

	sendEnvelope(t, a2, Envelope{
		Type:            "revoke",
		ProtocolVersion: protocolVersion,
		RevokeDeviceID:  "and-1",
	})
	// Sending to revoked and-1 must now return not_member (also synchronizes after revoke).
	sendEnvelope(t, a2, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		StoreIfOffline:  true,
		InboxID:         "after-revoke",
		Payload:         json.RawMessage(`{"x":1}`),
	})
	rejRev := readEnvelope(t, a2)
	if rejRev.Type != "inbox_rejected" || rejRev.Error != "not_member" {
		t.Fatalf("expected not_member after revoke, got %+v", rejRev)
	}
	if got := hub2.inbox.Snapshot("room-q", "and-1"); len(got) != 0 {
		t.Fatalf("expected and-1 inbox purged after revoke, got %d", len(got))
	}
	if got := hub2.inbox.Snapshot("room-q", "mac-1"); len(got) != 0 {
		t.Fatalf("expected items sent by revoked and-1 purged, got %d", len(got))
	}

	// TTL expiry test: store item for mac-1, advance 72h+1s, verify lazily pruned.
	sendEnvelope(t, a2, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "mac-1",
		StoreIfOffline:  true,
		InboxID:         "ttl-item-1",
		Payload:         json.RawMessage(`{"ttl":true}`),
	})
	ackTTL := readEnvelope(t, a2)
	if ackTTL.Type != "inbox_stored" {
		t.Fatalf("expected inbox_stored, got %+v", ackTTL)
	}
	clk.Advance(72*time.Hour + time.Second)
	if got := hub2.inbox.Snapshot("room-q", "mac-1"); len(got) != 0 {
		t.Fatalf("expected item expired after 72h, got %d", len(got))
	}
}

func TestInboxLargeBacklogExceedingSendQueueSizeDeliversInFIFO(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.SendQueueSize = 16 // Deliberately smaller than the 40 queued inbox items.
	cfg.RateLimitPerSec = 1000
	cfg.RateBurst = 1000
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	a := dialAuthedWS(t, srv.URL, "room-big", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a.CloseNow()
	_ = readEnvelope(t, a)
	b := dialAuthedWS(t, srv.URL, "room-big", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)
	_ = b.Close(websocket.StatusNormalClosure, "offline")
	_ = readUntilType(t, a, "peers")

	const total = 40
	for i := 0; i < total; i++ {
		sendEnvelope(t, a, Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			TargetDeviceID:  "and-1",
			StoreIfOffline:  true,
			InboxID:         fmt.Sprintf("item-%03d", i),
			Payload:         json.RawMessage(fmt.Sprintf(`{"i":%d}`, i)),
		})
		ack := readEnvelope(t, a)
		if ack.Type != "inbox_stored" {
			t.Fatalf("item %d expected inbox_stored, got %+v", i, ack)
		}
	}

	b2 := dialAuthedWS(t, srv.URL, "room-big", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer b2.CloseNow()
	_ = readUntilType(t, a, "peers")
	_ = readEnvelope(t, b2) // peers

	for i := 0; i < total; i++ {
		env := readEnvelope(t, b2)
		wantID := fmt.Sprintf("item-%03d", i)
		if env.Type != "inbox" || env.InboxID != wantID {
			t.Fatalf("position %d: expected inbox %s, got %+v", i, wantID, env)
		}
	}
}

func TestInboxBacklog40x60KiBRespectsByteBudgetAndAllowsConcurrentEnqueue(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 2, 0, 0, 0, 0, time.UTC))

	// Gate the 2nd write to "and-1" so we can deterministically exercise enqueueWait
	// hitting the maxQBytes/2 budget while a concurrent broadcastPeers & live relay enqueue.
	var writeCount atomic.Int32
	gateEntered := make(chan struct{})
	releaseGate := make(chan struct{})

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.SendQueueSize = 64
	cfg.SendQueueMaxBytes = 2 * 1024 * 1024 // 2 MiB default
	cfg.RateLimitPerSec = 1000
	cfg.RateBurst = 1000
	cfg.onBeforeWrite = func(ctx context.Context, deviceID string) {
		if deviceID != "and-1" {
			return
		}
		if writeCount.Add(1) == 2 {
			close(gateEntered)
			select {
			case <-releaseGate:
			case <-ctx.Done():
			}
		}
	}
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	a := dialAuthedWS(t, srv.URL, "room-budget", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a.CloseNow()
	_ = readEnvelope(t, a)

	b := dialAuthedWS(t, srv.URL, "room-budget", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)
	_ = b.Close(websocket.StatusNormalClosure, "offline")
	_ = readUntilType(t, a, "peers")

	// Reset writeCount before B reconnects with 40x60KiB (~2.4MiB > 2MiB SendQueueMaxBytes).
	writeCount.Store(0)
	const total = 40
	bigPayload := json.RawMessage(`{"blob":"` + strings.Repeat("A", 60*1024) + `"}`)
	for i := 0; i < total; i++ {
		sendEnvelope(t, a, Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			TargetDeviceID:  "and-1",
			StoreIfOffline:  true,
			InboxID:         fmt.Sprintf("big-%03d", i),
			Payload:         bigPayload,
		})
		ack := readEnvelope(t, a)
		if ack.Type != "inbox_stored" {
			t.Fatalf("item %d expected inbox_stored, got %+v", i, ack)
		}
	}

	b2 := dialAuthedWS(t, srv.URL, "room-budget", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer b2.CloseNow()
	b2.SetReadLimit(1 << 20)
	_ = readUntilType(t, a, "peers")

	// Wait until B2's writeLoop reaches the gate (after peers frame and at first inbox frame).
	select {
	case <-gateEntered:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for writeLoop gate")
	}

	// While backlog delivery is paused at the byte budget, connect a 3rd peer (triggers broadcastPeers -> enqueue)
	// and send a live relay (triggers enqueue). Neither may kick and-1 for slow consumer byte budget.
	c := dialAuthedWS(t, srv.URL, "room-budget", testRoomTokenA, "mac-1", testDevAuth3, "Mac", "macos")
	defer c.CloseNow()
	_ = readUntilType(t, a, "peers")
	_ = readEnvelope(t, c)

	sendEnvelope(t, a, Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		TargetDeviceID:  "and-1",
		Payload:         json.RawMessage(`{"live":"during-backlog"}`),
	})

	// Release gate so B2 drains all queued frames.
	close(releaseGate)

	var gotInbox []string
	gotLive := false
	gotPeersWith3 := false
	for len(gotInbox) < total || !gotLive || !gotPeersWith3 {
		env := readEnvelope(t, b2)
		switch env.Type {
		case "inbox":
			gotInbox = append(gotInbox, env.InboxID)
		case "relay":
			if string(env.Payload) == `{"live":"during-backlog"}` {
				gotLive = true
			}
		case "peers":
			if len(env.Peers) == 3 {
				gotPeersWith3 = true
			}
		}
	}
	for i := 0; i < total; i++ {
		want := fmt.Sprintf("big-%03d", i)
		if gotInbox[i] != want {
			t.Fatalf("inbox[%d]: want %s, got %s", i, want, gotInbox[i])
		}
	}
}

func TestInboxDeferredFlushCompactAccountingAndRevokedReconcile(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 3, 0, 0, 0, 0, time.UTC))
	dir := t.TempDir()
	stateFile := filepath.Join(dir, "relay-state.json")
	inboxFile := filepath.Join(dir, "inbox-state.json")

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.StateFilePath = stateFile
	cfg.InboxStateFile = inboxFile
	cfg.InboxFlushInterval = time.Hour // Disabled during test so we control Flush/Close explicitly.

	hub1 := newTestHub(t, cfg)
	// Store an item with pretty-printed (indented) JSON payload directly.
	indentedPayload := json.RawMessage("{\n  \"k\": \"v\",\n  \"n\": 42\n}")
	if _, err := hub1.inbox.Store("room-f", "dev-a", "dev-b", "msg-1", indentedPayload); err != nil {
		t.Fatalf("store: %v", err)
	}

	// P1-3: Store must NOT synchronously write to disk.
	if _, err := os.Stat(inboxFile); !os.IsNotExist(err) {
		t.Fatalf("expected inbox file not to be written synchronously on Store, stat err=%v", err)
	}

	compactLen := int64(len(`{"k":"v","n":42}`))
	hub1.inbox.mu.Lock()
	if hub1.inbox.totalBytes != compactLen {
		hub1.inbox.mu.Unlock()
		t.Fatalf("expected compact totalBytes %d, got %d", compactLen, hub1.inbox.totalBytes)
	}
	hub1.inbox.mu.Unlock()

	// Explicit Flush persists compact JSON (not MarshalIndent) with 0600 permissions.
	if err := hub1.inbox.Flush(); err != nil {
		t.Fatalf("flush: %v", err)
	}
	raw, err := os.ReadFile(inboxFile)
	if err != nil {
		t.Fatalf("read flushed inbox file: %v", err)
	}
	if strings.Contains(string(raw), "\n  ") {
		t.Fatalf("expected compact JSON (no MarshalIndent), got: %s", string(raw))
	}

	// Persist a relay-state where dev-b is revoked, then restart hub and verify P2-10 reconciles inbox!
	hub1.mu.Lock()
	hub1.registry["room-f"] = &RoomRecord{
		TokenHash: "dummy",
		Members: map[string]MemberRecord{
			"dev-a": {DeviceAuthHash: "a", Revoked: false},
			"dev-b": {DeviceAuthHash: "b", Revoked: true},
		},
	}
	if err := hub1.saveStateLocked(); err != nil {
		hub1.mu.Unlock()
		t.Fatalf("save relay state: %v", err)
	}
	hub1.mu.Unlock()
	hub1.Close()

	// Reloading just the InboxStore without Hub verifies exact compact byte accounting on reload.
	storeReloaded, err := newInboxStore(cfg)
	if err != nil {
		t.Fatalf("reload inbox store: %v", err)
	}
	if storeReloaded.totalBytes != compactLen || storeReloaded.roomBytes["room-f"] != compactLen {
		t.Fatalf("reloaded byte accounting drift: total=%d room=%d want=%d",
			storeReloaded.totalBytes, storeReloaded.roomBytes["room-f"], compactLen)
	}

	// Reloading via NewHub reconciles revoked member dev-b and purges its persisted inbox items.
	hub2 := newTestHub(t, cfg)
	defer hub2.Close()
	if rem := hub2.inbox.Snapshot("room-f", "dev-b"); len(rem) != 0 {
		t.Fatalf("expected revoked member dev-b inbox purged on startup, got %d items", len(rem))
	}
}

func TestInboxPerRoomQuotaIsolatesOtherRooms(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 4, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.InboxMaxBytesPerRecipient = 1000
	cfg.InboxMaxBytesPerRoom = 100
	cfg.InboxMaxGlobalBytes = 1000

	store, err := newInboxStore(cfg)
	if err != nil {
		t.Fatalf("newInboxStore: %v", err)
	}
	payload60 := json.RawMessage(`{"p":"` + strings.Repeat("x", 52) + `"}`) // 60 bytes
	if len(payload60) != 60 {
		t.Fatalf("expected 60-byte payload, got %d", len(payload60))
	}

	if _, err := store.Store("room-a", "dev-1", "dev-2", "a-1", payload60); err != nil {
		t.Fatalf("room-a item 1: %v", err)
	}
	// Second 60-byte item to a DIFFERENT recipient in room-a exceeds per-room 100B cap!
	if _, err := store.Store("room-a", "dev-1", "dev-3", "a-2", payload60); err != errInboxQuota {
		t.Fatalf("expected errInboxQuota for room-a overflow, got %v", err)
	}
	// Meanwhile room-b is completely unaffected by room-a's quota!
	if _, err := store.Store("room-b", "dev-1", "dev-2", "b-1", payload60); err != nil {
		t.Fatalf("expected room-b to succeed independently, got %v", err)
	}
}

func TestInboxInvalidInboxIDRepliesRejected(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 5, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	a := dialAuthedWS(t, srv.URL, "room-invid", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a.CloseNow()
	_ = readEnvelope(t, a)
	b := dialAuthedWS(t, srv.URL, "room-invid", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)
	_ = b.Close(websocket.StatusNormalClosure, "offline")
	_ = readUntilType(t, a, "peers")

	for _, badID := range []string{"", "ab", "bad id!"} {
		sendEnvelope(t, a, Envelope{
			Type:            "relay",
			ProtocolVersion: protocolVersion,
			TargetDeviceID:  "and-1",
			StoreIfOffline:  true,
			InboxID:         badID,
			Payload:         json.RawMessage(`{"x":1}`),
		})
		rej := readEnvelope(t, a)
		if rej.Type != "inbox_rejected" || rej.Error != "invalid_inbox_id" {
			t.Fatalf("inboxId=%q: expected inbox_rejected(invalid_inbox_id), got %+v", badID, rej)
		}
	}
}

func TestInboxConcurrentRevokeAndStoreNoTOCTOU(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 6, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	hub := newTestHub(t, cfg)
	defer hub.Close()

	// Seed room with two registered members; target is offline.
	hub.mu.Lock()
	hub.registry["room-race"] = &RoomRecord{
		TokenHash: "tok",
		Members: map[string]MemberRecord{
			"win-1": {DeviceAuthHash: "h1", Revoked: false},
			"and-1": {DeviceAuthHash: "h2", Revoked: false},
		},
	}
	ctxA, cancelA := context.WithCancel(context.Background())
	defer cancelA()
	clientA := &Client{
		roomID:    "room-race",
		info:      PeerInfo{DeviceID: "win-1"},
		sendCh:    make(chan []byte, 256),
		ctx:       ctxA,
		cancel:    cancelA,
		maxQBytes: 4 * 1024 * 1024,
	}
	hub.sessions["room-race"] = &RoomSession{
		clients: map[string]*Client{"win-1": clientA},
	}
	hub.mu.Unlock()

	var wg sync.WaitGroup
	startCh := make(chan struct{})
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-startCh
			hub.relay(clientA, Envelope{
				Type:            "relay",
				ProtocolVersion: protocolVersion,
				TargetDeviceID:  "and-1",
				StoreIfOffline:  true,
				InboxID:         fmt.Sprintf("race-msg-%02d", idx),
				Payload:         json.RawMessage(`{"r":1}`),
			})
		}(i)
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		<-startCh
		_ = hub.revokeMember(clientA, "and-1")
	}()

	close(startCh)
	wg.Wait()

	// After revokeMember completes, ZERO items may remain for revoked member and-1!
	if rem := hub.inbox.Snapshot("room-race", "and-1"); len(rem) != 0 {
		t.Fatalf("TOCTOU leak: found %d inbox items for revoked member and-1", len(rem))
	}
}

func TestInboxPushImmediatelyWhenTargetOnlineAfterStore(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 7, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	a := dialAuthedWS(t, srv.URL, "room-push", testRoomTokenA, "win-1", testDevAuth1, "Win", "windows")
	defer a.CloseNow()
	_ = readEnvelope(t, a)
	b := dialAuthedWS(t, srv.URL, "room-push", testRoomTokenA, "and-1", testDevAuth2, "And", "android")
	defer b.CloseNow()
	_ = readEnvelope(t, a)
	_ = readEnvelope(t, b)

	// Simulate an item stored right as B came online: pushStoredInboxIfOnline must
	// deliver the inbox envelope immediately without waiting for B to reconnect.
	storedAt, err := hub.inbox.Store("room-push", "win-1", "and-1", "push-now-1", json.RawMessage(`{"fast":true}`))
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	hub.pushStoredInboxIfOnline(InboxItem{
		RoomID:         "room-push",
		FromDeviceID:   "win-1",
		TargetDeviceID: "and-1",
		InboxID:        "push-now-1",
		StoredAt:       storedAt,
		Payload:        json.RawMessage(`{"fast":true}`),
	})

	got := readEnvelope(t, b)
	if got.Type != "inbox" || got.InboxID != "push-now-1" || string(got.Payload) != `{"fast":true}` {
		t.Fatalf("expected immediate inbox push, got %+v", got)
	}
}

func TestEnqueueWaitSmallBacklogRespectsSlotBudgetAndAllowsConcurrentEnqueue(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	const queueCap = 64
	const totalBacklog = 100
	c := &Client{
		roomID:    "room-slot-budget",
		info:      PeerInfo{DeviceID: "and-1"},
		sendCh:    make(chan []byte, queueCap),
		ctx:       ctx,
		cancel:    cancel,
		maxQBytes: 2 * 1024 * 1024,
	}

	smallFrame := []byte(strings.Repeat("a", 600))
	backlogDone := make(chan int, 1)
	go func() {
		sent := 0
		for i := 0; i < totalBacklog; i++ {
			if !c.enqueueWait(smallFrame) {
				break
			}
			sent++
		}
		backlogDone <- sent
	}()

	// Wait deterministically until enqueueWait has filled its slot budget (cap/2 = 32)
	// and parked on qNotify, with the writer completely blocked.
	deadline := time.Now().Add(5 * time.Second)
	for {
		c.qMu.Lock()
		parked := c.qNotify != nil && len(c.sendCh) == queueCap/2
		c.qMu.Unlock()
		if parked {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for enqueueWait to park at slotBudget=%d (len=%d)", queueCap/2, len(c.sendCh))
		}
		runtime.Gosched()
	}

	// While writer is blocked and backlog is paused, concurrent non-blocking enqueue
	// calls (e.g. broadcastPeers / live relay) must succeed without aborting the client.
	liveFrame := []byte(`{"type":"relay","payload":{"live":true}}`)
	for i := 0; i < 8; i++ {
		if !c.enqueue(liveFrame) {
			t.Fatalf("concurrent enqueue %d returned false while backlog was parked", i)
		}
	}
	c.abortMu.Lock()
	aborted := c.aborted
	abortReason := c.abortReason
	c.abortMu.Unlock()
	if aborted {
		t.Fatalf("client must not be aborted during small-message backlog, got reason=%q", abortReason)
	}

	// Simulate writeLoop draining all frames (100 backlog + 8 live = 108 total).
	drained := 0
	const wantTotal = totalBacklog + 8
	drainDone := make(chan struct{})
	go func() {
		defer close(drainDone)
		for drained < wantTotal {
			frame := <-c.sendCh
			c.qMu.Lock()
			c.queuedBytes -= len(frame)
			c.notifyDrainLocked()
			c.qMu.Unlock()
			drained++
		}
	}()

	select {
	case sent := <-backlogDone:
		if sent != totalBacklog {
			t.Fatalf("expected all %d backlog frames enqueued, got %d", totalBacklog, sent)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for backlog delivery to finish")
	}
	select {
	case <-drainDone:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out draining frames, drained=%d/%d", drained, wantTotal)
	}
	c.abortMu.Lock()
	aborted = c.aborted
	c.abortMu.Unlock()
	if aborted {
		t.Fatal("client aborted unexpectedly")
	}
}

func TestInboxFlushDoesNotBlockStoreAndRetriesOnWriteError(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 11, 8, 0, 0, 0, 0, time.UTC))
	dir := t.TempDir()
	inboxFile := filepath.Join(dir, "inbox-state.json")

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.InboxStateFile = inboxFile
	store, err := newInboxStore(cfg)
	if err != nil {
		t.Fatalf("newInboxStore: %v", err)
	}

	if _, err := store.Store("room-nb", "win-1", "and-1", "msg-1", json.RawMessage(`{"n":1}`)); err != nil {
		t.Fatalf("store msg-1: %v", err)
	}

	writeStarted := make(chan struct{})
	releaseWrite := make(chan struct{})
	simulatedErr := errors.New("simulated disk write failure")
	store.writeFile = func(path string, data []byte) error {
		close(writeStarted)
		<-releaseWrite
		return simulatedErr
	}

	flushErrCh := make(chan error, 1)
	go func() {
		flushErrCh <- store.Flush()
	}()

	select {
	case <-writeStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for Flush to enter writeFile")
	}

	// While Flush is blocked in disk I/O, Store must NOT block on s.mu.
	storeDone := make(chan error, 1)
	go func() {
		_, err := store.Store("room-nb", "win-1", "and-1", "msg-2", json.RawMessage(`{"n":2}`))
		storeDone <- err
	}()
	select {
	case err := <-storeDone:
		if err != nil {
			t.Fatalf("concurrent Store failed: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Store blocked while Flush was performing disk I/O")
	}

	// Unblock Flush with an error and verify dirty is restored so next Flush persists both items.
	close(releaseWrite)
	select {
	case err := <-flushErrCh:
		if !errors.Is(err, simulatedErr) {
			t.Fatalf("expected simulated write error, got %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for Flush to return")
	}

	store.mu.Lock()
	dirtyAfterErr := store.dirty
	store.mu.Unlock()
	if !dirtyAfterErr {
		t.Fatal("expected dirty=true after failed Flush")
	}

	store.writeFile = atomicWriteFile0600
	if err := store.Flush(); err != nil {
		t.Fatalf("retry Flush: %v", err)
	}
	reloaded, err := newInboxStore(cfg)
	if err != nil {
		t.Fatalf("reload inbox store: %v", err)
	}
	items := reloaded.Snapshot("room-nb", "and-1")
	if len(items) != 2 || items[0].InboxID != "msg-1" || items[1].InboxID != "msg-2" {
		t.Fatalf("expected both msg-1 and msg-2 persisted after retry Flush, got %+v", items)
	}
}

