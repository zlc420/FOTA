package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	protocolVersion = 2
)

type HubConfig struct {
	MaxRooms          int
	MaxClientsPerRoom int
	MaxTotalClients   int
	MaxMessageBytes   int64
	SendQueueSize     int
	AuthTimeout       time.Duration
	WriteTimeout      time.Duration
	PingInterval      time.Duration
	RateLimitPerSec   float64
	RateBurst         float64
}

func DefaultHubConfig() HubConfig {
	return HubConfig{
		MaxRooms:          1000,
		MaxClientsPerRoom: 32,
		MaxTotalClients:   2000,
		MaxMessageBytes:   1 * 1024 * 1024, // 1 MiB
		SendQueueSize:     64,
		AuthTimeout:       5 * time.Second,
		WriteTimeout:      5 * time.Second,
		PingInterval:      25 * time.Second,
		RateLimitPerSec:   30,
		RateBurst:         60,
	}
}

type PeerInfo struct {
	DeviceID   string `json:"deviceId"`
	DeviceName string `json:"deviceName"`
	Platform   string `json:"platform"`
	JoinedAt   string `json:"joinedAt"`
}

type Envelope struct {
	Type            string          `json:"type"`
	ProtocolVersion int             `json:"protocolVersion,omitempty"`
	RoomID          string          `json:"roomId,omitempty"`
	RoomToken       string          `json:"roomToken,omitempty"`
	DeviceID        string          `json:"deviceId,omitempty"`
	DeviceAuth      string          `json:"deviceAuth,omitempty"`
	DeviceName      string          `json:"deviceName,omitempty"`
	Platform        string          `json:"platform,omitempty"`
	FromDeviceID    string          `json:"fromDeviceId,omitempty"`
	TargetDeviceID  string          `json:"targetDeviceId,omitempty"`
	Peers           []PeerInfo      `json:"peers,omitempty"`
	Payload         json.RawMessage `json:"payload,omitempty"`
	Error           string          `json:"error,omitempty"`
}

type tokenBucket struct {
	mu       sync.Mutex
	tokens   float64
	burst    float64
	rate     float64
	lastTime time.Time
}

func newTokenBucket(rate, burst float64) *tokenBucket {
	return &tokenBucket{
		tokens:   burst,
		burst:    burst,
		rate:     rate,
		lastTime: time.Now(),
	}
}

func (tb *tokenBucket) allow() bool {
	tb.mu.Lock()
	defer tb.mu.Unlock()

	now := time.Now()
	elapsed := now.Sub(tb.lastTime).Seconds()
	tb.lastTime = now
	tb.tokens += elapsed * tb.rate
	if tb.tokens > tb.burst {
		tb.tokens = tb.burst
	}
	if tb.tokens < 1 {
		return false
	}
	tb.tokens -= 1
	return true
}

type Client struct {
	roomID         string
	info           PeerInfo
	deviceAuthHash [32]byte
	conn           *websocket.Conn
	sendCh         chan []byte
	ctx            context.Context
	cancel         context.CancelFunc
	limiter        *tokenBucket
	closeOnce      sync.Once
}

func (c *Client) enqueue(data []byte) bool {
	select {
	case <-c.ctx.Done():
		return false
	default:
	}

	select {
	case c.sendCh <- data:
		return true
	default:
		// Isolate slow consumer: disconnect rather than blocking other room peers.
		c.closeWithStatus(websocket.StatusPolicyViolation, "slow consumer")
		return false
	}
}

func (c *Client) closeWithStatus(code websocket.StatusCode, reason string) {
	c.closeOnce.Do(func() {
		c.cancel()
		_ = c.conn.Close(code, reason)
	})
}

func (c *Client) writeLoop(writeTimeout, pingInterval time.Duration) {
	ticker := time.NewTicker(pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-c.ctx.Done():
			return
		case data := <-c.sendCh:
			wctx, cancel := context.WithTimeout(c.ctx, writeTimeout)
			err := c.conn.Write(wctx, websocket.MessageText, data)
			cancel()
			if err != nil {
				c.closeWithStatus(websocket.StatusGoingAway, "write failed")
				return
			}
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(c.ctx, writeTimeout)
			err := c.conn.Ping(pctx)
			cancel()
			if err != nil {
				c.closeWithStatus(websocket.StatusGoingAway, "ping timeout")
				return
			}
		}
	}
}

type Room struct {
	tokenHash [32]byte
	clients   map[string]*Client
}

type Hub struct {
	cfg   HubConfig
	mu    sync.RWMutex
	rooms map[string]*Room
	total int
}

func NewHub(cfg HubConfig) *Hub {
	return &Hub{
		cfg:   cfg,
		rooms: make(map[string]*Room),
	}
}

var (
	errInvalidRoomAuth     = errors.New("invalid room credentials")
	errDeviceAuthMismatch  = errors.New("device identity mismatch")
	errServerCapacityLimit = errors.New("server capacity limit reached")
	errRoomCapacityLimit   = errors.New("room capacity limit reached")
)

func (h *Hub) register(c *Client, roomTokenHash [32]byte) error {
	h.mu.Lock()
	room, exists := h.rooms[c.roomID]
	if !exists {
		if len(h.rooms) >= h.cfg.MaxRooms || h.total >= h.cfg.MaxTotalClients {
			h.mu.Unlock()
			return errServerCapacityLimit
		}
		room = &Room{
			tokenHash: roomTokenHash,
			clients:   make(map[string]*Client),
		}
		h.rooms[c.roomID] = room
	} else {
		if subtle.ConstantTimeCompare(room.tokenHash[:], roomTokenHash[:]) != 1 {
			h.mu.Unlock()
			return errInvalidRoomAuth
		}
	}

	var replaced *Client
	if existing, dup := room.clients[c.info.DeviceID]; dup {
		if subtle.ConstantTimeCompare(existing.deviceAuthHash[:], c.deviceAuthHash[:]) != 1 {
			h.mu.Unlock()
			return errDeviceAuthMismatch
		}
		replaced = existing
	} else {
		if len(room.clients) >= h.cfg.MaxClientsPerRoom {
			h.mu.Unlock()
			return errRoomCapacityLimit
		}
		if h.total >= h.cfg.MaxTotalClients {
			h.mu.Unlock()
			return errServerCapacityLimit
		}
		h.total++
	}

	room.clients[c.info.DeviceID] = c
	h.mu.Unlock()

	if replaced != nil {
		replaced.closeWithStatus(websocket.StatusNormalClosure, "replaced by verified reconnect")
	}

	h.broadcastPeers(c.roomID)
	return nil
}

func (h *Hub) unregister(c *Client) {
	h.mu.Lock()
	if room, ok := h.rooms[c.roomID]; ok {
		if cur, exists := room.clients[c.info.DeviceID]; exists && cur == c {
			delete(room.clients, c.info.DeviceID)
			h.total--
		}
		if len(room.clients) == 0 {
			delete(h.rooms, c.roomID)
		}
	}
	h.mu.Unlock()

	c.closeWithStatus(websocket.StatusNormalClosure, "disconnected")
	h.broadcastPeers(c.roomID)
}

func (h *Hub) broadcastPeers(roomID string) {
	h.mu.RLock()
	room, ok := h.rooms[roomID]
	if !ok {
		h.mu.RUnlock()
		return
	}
	peers := make([]PeerInfo, 0, len(room.clients))
	clients := make([]*Client, 0, len(room.clients))
	for _, client := range room.clients {
		peers = append(peers, client.info)
		clients = append(clients, client)
	}
	h.mu.RUnlock()

	data, err := json.Marshal(Envelope{
		Type:            "peers",
		ProtocolVersion: protocolVersion,
		RoomID:          roomID,
		Peers:           peers,
	})
	if err != nil {
		return
	}
	for _, client := range clients {
		client.enqueue(data)
	}
}

func (h *Hub) relay(sender *Client, env Envelope) {
	out := Envelope{
		Type:            "relay",
		ProtocolVersion: protocolVersion,
		RoomID:          sender.roomID,
		FromDeviceID:    sender.info.DeviceID,
		TargetDeviceID:  env.TargetDeviceID,
		Payload:         env.Payload,
	}
	data, err := json.Marshal(out)
	if err != nil {
		return
	}

	h.mu.RLock()
	room, ok := h.rooms[sender.roomID]
	if !ok {
		h.mu.RUnlock()
		return
	}
	targets := make([]*Client, 0, len(room.clients))
	if env.TargetDeviceID != "" {
		if target, exists := room.clients[env.TargetDeviceID]; exists && target != sender {
			targets = append(targets, target)
		}
	} else {
		for id, client := range room.clients {
			if id != sender.info.DeviceID {
				targets = append(targets, client)
			}
		}
	}
	h.mu.RUnlock()

	for _, target := range targets {
		target.enqueue(data)
	}
}

func newMux(hub *Hub) *http.ServeMux {
	mux := http.NewServeMux()

	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":          "ok",
			"protocolVersion": protocolVersion,
			"time":            time.Now().UTC().Format(time.RFC3339),
		})
	})

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		// Reject credentials passed via URL query string to prevent proxy log leakage.
		if r.URL.RawQuery != "" {
			http.Error(w, "credentials must be sent in the post-upgrade auth frame", http.StatusBadRequest)
			return
		}

		conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			InsecureSkipVerify: true, // Native mobile/desktop clients do not send browser Origin headers.
		})
		if err != nil {
			return
		}
		conn.SetReadLimit(hub.cfg.MaxMessageBytes)

		authCtx, authCancel := context.WithTimeout(r.Context(), hub.cfg.AuthTimeout)
		msgType, rawAuth, err := conn.Read(authCtx)
		authCancel()
		if err != nil || msgType != websocket.MessageText {
			_ = conn.Close(websocket.StatusPolicyViolation, "auth required")
			return
		}

		var authEnv Envelope
		if err := json.Unmarshal(rawAuth, &authEnv); err != nil || authEnv.Type != "auth" {
			_ = conn.Close(websocket.StatusPolicyViolation, "invalid auth frame")
			return
		}
		if authEnv.ProtocolVersion != protocolVersion {
			_ = conn.Close(websocket.StatusPolicyViolation, "unsupported protocol version")
			return
		}

		roomID := strings.TrimSpace(authEnv.RoomID)
		roomToken := strings.TrimSpace(authEnv.RoomToken)
		deviceID := strings.TrimSpace(authEnv.DeviceID)
		deviceAuth := strings.TrimSpace(authEnv.DeviceAuth)
		deviceName := strings.TrimSpace(authEnv.DeviceName)
		platform := strings.TrimSpace(authEnv.Platform)

		if len(roomID) < 4 || len(roomToken) < 16 || len(deviceID) < 4 || len(deviceAuth) < 16 {
			_ = conn.Close(websocket.StatusPolicyViolation, "missing or weak auth fields")
			return
		}
		if deviceName == "" {
			deviceName = deviceID
		}
		if platform == "" {
			platform = "unknown"
		}

		clientCtx, clientCancel := context.WithCancel(context.Background())
		client := &Client{
			roomID: roomID,
			info: PeerInfo{
				DeviceID:   deviceID,
				DeviceName: deviceName,
				Platform:   platform,
				JoinedAt:   time.Now().UTC().Format(time.RFC3339),
			},
			deviceAuthHash: sha256.Sum256([]byte(deviceAuth)),
			conn:           conn,
			sendCh:         make(chan []byte, hub.cfg.SendQueueSize),
			ctx:            clientCtx,
			cancel:         clientCancel,
			limiter:        newTokenBucket(hub.cfg.RateLimitPerSec, hub.cfg.RateBurst),
		}

		roomTokenHash := sha256.Sum256([]byte(roomToken))
		if err := hub.register(client, roomTokenHash); err != nil {
			clientCancel()
			_ = conn.Close(websocket.StatusPolicyViolation, err.Error())
			return
		}

		go client.writeLoop(hub.cfg.WriteTimeout, hub.cfg.PingInterval)
		defer hub.unregister(client)

		for {
			msgType, payload, err := conn.Read(client.ctx)
			if err != nil {
				return
			}
			if msgType != websocket.MessageText {
				continue
			}
			if !client.limiter.allow() {
				client.closeWithStatus(websocket.StatusPolicyViolation, "rate limit exceeded")
				return
			}

			var env Envelope
			if err := json.Unmarshal(payload, &env); err != nil {
				continue
			}
			if env.Type == "relay" && env.ProtocolVersion == protocolVersion && len(env.Payload) > 0 {
				hub.relay(client, env)
			}
		}
	})

	return mux
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	hub := NewHub(DefaultHubConfig())
	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           newMux(hub),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	certFile := os.Getenv("TLS_CERT_FILE")
	keyFile := os.Getenv("TLS_KEY_FILE")
	if certFile != "" && keyFile != "" {
		log.Printf("FOTA relay server (TLS/WSS) listening on %s", srv.Addr)
		if err := srv.ListenAndServeTLS(certFile, keyFile); err != nil {
			log.Fatal(err)
		}
		return
	}

	log.Printf("FOTA relay server listening on %s (terminate TLS at reverse proxy for production)", srv.Addr)
	if err := srv.ListenAndServe(); err != nil {
		log.Fatal(err)
	}
}
