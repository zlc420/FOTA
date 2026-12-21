package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
)

const (
	protocolVersion = 2
	maxIDLen        = 64
	maxNameLen      = 64
	maxPlatformLen  = 16
	maxTokenLen     = 128
)

type HubConfig struct {
	MaxRooms           int
	MaxMembersPerRoom  int
	MaxClientsPerRoom  int
	MaxTotalClients    int
	MaxPendingAuth     int
	MaxMessageBytes    int64
	SendQueueSize      int
	SendQueueMaxBytes  int
	AuthTimeout        time.Duration
	WriteTimeout       time.Duration
	PingInterval       time.Duration
	RateLimitPerSec    float64
	RateBurst          float64
	AuthRatePerSec     float64
	AuthBurst          float64
	StateFilePath      string
	AllowedOriginGlobs []string
	TrustedProxyCIDRs  []string

	AccountStateFile string
	ServerKeyFile    string
	SMTPHost         string
	SMTPPort         string
	SMTPUser         string
	SMTPPass         string
	SMTPFrom         string

	InboxStateFile            string
	InboxTTL                  time.Duration
	InboxCleanupInterval      time.Duration
	InboxFlushInterval        time.Duration
	InboxMaxItemsPerRecipient int
	InboxMaxBytesPerRecipient int64
	InboxMaxBytesPerRoom      int64
	InboxMaxGlobalBytes       int64
	InboxMaxItemBytes         int

	now           func() time.Time
	sendMail      func(to, code string) error
	onBeforeWrite func(ctx context.Context, deviceID string)
}

func parseEnvDuration(name string, fallback time.Duration) time.Duration {
	raw := strings.TrimSpace(os.Getenv(name))
	if raw == "" {
		return fallback
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d <= 0 {
		return fallback
	}
	return d
}

func parseEnvInt64(name string, fallback int64) int64 {
	raw := strings.TrimSpace(os.Getenv(name))
	if raw == "" {
		return fallback
	}
	v, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || v <= 0 {
		return fallback
	}
	return v
}

func parseEnvCSV(name string) []string {
	raw := strings.TrimSpace(os.Getenv(name))
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func DefaultHubConfig() HubConfig {
	return HubConfig{
		MaxRooms:            10000,
		MaxMembersPerRoom:   32,
		MaxClientsPerRoom:   32,
		MaxTotalClients:     2000,
		MaxPendingAuth:      128,
		MaxMessageBytes:     1 * 1024 * 1024, // 1 MiB
		SendQueueSize:       64,
		SendQueueMaxBytes:   2 * 1024 * 1024, // 2 MiB queued per client
		AuthTimeout:         5 * time.Second,
		WriteTimeout:        5 * time.Second,
		PingInterval:        25 * time.Second,
		RateLimitPerSec:     200,
		RateBurst:           400,
		AuthRatePerSec:      20,
		AuthBurst:           40,
		StateFilePath:       os.Getenv("STATE_FILE"),
		TrustedProxyCIDRs:   parseEnvCSV("TRUSTED_PROXY_CIDRS"),
		AccountStateFile:    os.Getenv("ACCOUNT_STATE_FILE"),
		ServerKeyFile:       os.Getenv("SERVER_KEY_FILE"),
		SMTPHost:            os.Getenv("SMTP_HOST"),
		SMTPPort:            os.Getenv("SMTP_PORT"),
		SMTPUser:            os.Getenv("SMTP_USER"),
		SMTPPass:            os.Getenv("SMTP_PASS"),
		SMTPFrom:            os.Getenv("SMTP_FROM"),
		InboxStateFile:      os.Getenv("INBOX_STATE_FILE"),
		InboxTTL:            parseEnvDuration("INBOX_TTL", defaultInboxTTL),
		InboxFlushInterval:  defaultInboxFlushInterval,
		InboxMaxGlobalBytes: parseEnvInt64("INBOX_MAX_GLOBAL_BYTES", inboxMaxGlobalBytes),
	}
}

type PeerInfo struct {
	DeviceID   string `json:"deviceId"`
	DeviceName string `json:"deviceName"`
	Platform   string `json:"platform"`
	PublicKey  string `json:"publicKey,omitempty"`
	JoinedAt   string `json:"joinedAt"`
}

type Envelope struct {
	Type            string          `json:"type"`
	ProtocolVersion int             `json:"protocolVersion,omitempty"`
	RoomID          string          `json:"roomId,omitempty"`
	RoomToken       string          `json:"roomToken,omitempty"`
	RotateRoomToken string          `json:"rotateRoomToken,omitempty"`
	RevokeDeviceID  string          `json:"revokeDeviceId,omitempty"`
	DeviceID        string          `json:"deviceId,omitempty"`
	DeviceAuth      string          `json:"deviceAuth,omitempty"`
	PublicKey       string          `json:"publicKey,omitempty"`
	DeviceName      string          `json:"deviceName,omitempty"`
	Platform        string          `json:"platform,omitempty"`
	FromDeviceID    string          `json:"fromDeviceId,omitempty"`
	TargetDeviceID  string          `json:"targetDeviceId,omitempty"`
	StoreIfOffline  bool            `json:"storeIfOffline,omitempty"`
	InboxID         string          `json:"inboxId,omitempty"`
	StoredAt        string          `json:"storedAt,omitempty"`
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
	now      func() time.Time
}

func newTokenBucket(rate, burst float64) *tokenBucket {
	return newTokenBucketWithClock(rate, burst, time.Now)
}

func newTokenBucketWithClock(rate, burst float64, nowFn func() time.Time) *tokenBucket {
	if nowFn == nil {
		nowFn = time.Now
	}
	return &tokenBucket{
		tokens:   burst,
		burst:    burst,
		rate:     rate,
		lastTime: nowFn(),
		now:      nowFn,
	}
}

func (tb *tokenBucket) allow() bool {
	tb.mu.Lock()
	defer tb.mu.Unlock()

	now := tb.now()
	elapsed := now.Sub(tb.lastTime).Seconds()
	tb.lastTime = now
	if elapsed > 0 {
		tb.tokens += elapsed * tb.rate
		if tb.tokens > tb.burst {
			tb.tokens = tb.burst
		}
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

	qMu         sync.Mutex
	queuedBytes int
	maxQBytes   int
	qNotify     chan struct{}

	abortMu     sync.Mutex
	abortCode   websocket.StatusCode
	abortReason string
	aborted     bool

	onBeforeWrite func(ctx context.Context, deviceID string)
	closeOnce     sync.Once
}

func (c *Client) notifyDrainLocked() {
	if c.qNotify != nil {
		close(c.qNotify)
		c.qNotify = nil
	}
}

// enqueue is strictly non-blocking and NEVER performs network I/O or waits for a
// WebSocket close handshake on the caller's fan-out goroutine.
func (c *Client) enqueue(data []byte) bool {
	c.qMu.Lock()
	if c.ctx.Err() != nil {
		c.qMu.Unlock()
		return false
	}
	if c.queuedBytes+len(data) > c.maxQBytes {
		c.qMu.Unlock()
		c.abortAsync(websocket.StatusPolicyViolation, "slow consumer byte budget exceeded")
		return false
	}
	select {
	case c.sendCh <- data:
		c.queuedBytes += len(data)
		c.qMu.Unlock()
		return true
	default:
		c.qMu.Unlock()
		c.abortAsync(websocket.StatusPolicyViolation, "slow consumer queue full")
		return false
	}
}

// enqueueWait blocks until queuedBytes+len(data) fits within maxQBytes/2
// (or queuedBytes == 0 to allow a single large valid frame without deadlocking)
// and sendCh has headroom (len(sendCh) < max(1, cap(sendCh)/2)), or c.ctx is
// cancelled.
func (c *Client) enqueueWait(data []byte) bool {
	budget := c.maxQBytes / 2
	if budget <= 0 {
		budget = c.maxQBytes
	}
	slotBudget := cap(c.sendCh) / 2
	if slotBudget < 1 {
		slotBudget = 1
	}

	for {
		c.qMu.Lock()
		if c.ctx.Err() != nil {
			c.qMu.Unlock()
			return false
		}
		if len(c.sendCh) < slotBudget && (c.queuedBytes == 0 || c.queuedBytes+len(data) <= budget) {
			select {
			case c.sendCh <- data:
				c.queuedBytes += len(data)
				c.qMu.Unlock()
				return true
			default:
			}
		}
		ch := c.qNotify
		if ch == nil {
			ch = make(chan struct{})
			c.qNotify = ch
		}
		c.qMu.Unlock()

		select {
		case <-ch:
		case <-c.ctx.Done():
			return false
		}
	}
}

func (c *Client) abortAsync(code websocket.StatusCode, reason string) {
	c.abortMu.Lock()
	if !c.aborted {
		c.aborted = true
		c.abortCode = code
		c.abortReason = reason
	}
	c.abortMu.Unlock()
	c.cancel()
}

func (c *Client) finalizeClose(defaultCode websocket.StatusCode, defaultReason string) {
	c.closeOnce.Do(func() {
		c.cancel()
		code := defaultCode
		reason := defaultReason
		c.abortMu.Lock()
		wasAborted := c.aborted
		if wasAborted {
			code = c.abortCode
			reason = c.abortReason
		}
		c.abortMu.Unlock()

		// Use CloseNow if terminated due to slow consumer / write stall so we do
		// not block waiting on a stalled TCP socket.
		if wasAborted {
			_ = c.conn.CloseNow()
			return
		}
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
			c.qMu.Lock()
			c.queuedBytes -= len(data)
			c.notifyDrainLocked()
			c.qMu.Unlock()

			if c.onBeforeWrite != nil {
				c.onBeforeWrite(c.ctx, c.info.DeviceID)
				if c.ctx.Err() != nil {
					return
				}
			}

			wctx, cancel := context.WithTimeout(c.ctx, writeTimeout)
			err := c.conn.Write(wctx, websocket.MessageText, data)
			cancel()
			if err != nil {
				c.abortAsync(websocket.StatusGoingAway, "write failed")
				return
			}
		case <-ticker.C:
			pctx, cancel := context.WithTimeout(c.ctx, writeTimeout)
			err := c.conn.Ping(pctx)
			cancel()
			if err != nil {
				c.abortAsync(websocket.StatusGoingAway, "ping timeout")
				return
			}
		}
	}
}

type MemberRecord struct {
	DeviceAuthHash string `json:"deviceAuthHash"`
	PublicKey      string `json:"publicKey,omitempty"`
	Revoked        bool   `json:"revoked,omitempty"`
	RegisteredAt   string `json:"registeredAt"`
}

type RoomRecord struct {
	TokenHash string                  `json:"tokenHash"`
	Members   map[string]MemberRecord `json:"members"`
	CreatedAt string                  `json:"createdAt"`
}

type persistedState struct {
	Rooms map[string]RoomRecord `json:"rooms"`
}

type RoomSession struct {
	clients map[string]*Client
}

type Hub struct {
	cfg           HubConfig
	mu            sync.RWMutex
	registry      map[string]*RoomRecord
	sessions      map[string]*RoomSession
	totalSessions int
	pendingSem    chan struct{}
	authLimiter   *tokenBucket
	accounts      *AccountStore
	inbox         *InboxStore
	now           func() time.Time
	stopCh        chan struct{}
	closeOnce     sync.Once
	bgWG          sync.WaitGroup
}

func NewHub(cfg HubConfig) (*Hub, error) {
	if cfg.MaxPendingAuth <= 0 {
		cfg.MaxPendingAuth = 64
	}
	if cfg.SendQueueMaxBytes <= 0 {
		cfg.SendQueueMaxBytes = 2 * 1024 * 1024
	}
	if cfg.MaxMembersPerRoom <= 0 {
		cfg.MaxMembersPerRoom = 32
	}
	if cfg.AuthRatePerSec <= 0 {
		cfg.AuthRatePerSec = 20
		cfg.AuthBurst = 40
	}
	nowFn := cfg.now
	if nowFn == nil {
		nowFn = time.Now
	}

	accounts, err := newAccountStore(cfg)
	if err != nil {
		return nil, err
	}
	inbox, err := newInboxStore(cfg)
	if err != nil {
		return nil, err
	}

	h := &Hub{
		cfg:         cfg,
		registry:    make(map[string]*RoomRecord),
		sessions:    make(map[string]*RoomSession),
		pendingSem:  make(chan struct{}, cfg.MaxPendingAuth),
		authLimiter: newTokenBucketWithClock(cfg.AuthRatePerSec, cfg.AuthBurst, nowFn),
		accounts:    accounts,
		inbox:       inbox,
		now:         nowFn,
		stopCh:      make(chan struct{}),
	}
	if err := h.loadState(); err != nil {
		return nil, err
	}
	// P2-10: Reconcile inbox against any revoked members loaded from relay state.
	for roomID, reg := range h.registry {
		for devID, m := range reg.Members {
			if m.Revoked {
				h.inbox.PurgeMember(roomID, devID)
			}
		}
	}
	_ = h.inbox.Flush()

	if cfg.InboxCleanupInterval > 0 {
		h.bgWG.Add(1)
		go func(interval time.Duration) {
			defer h.bgWG.Done()
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-h.stopCh:
					return
				case <-ticker.C:
					h.inbox.PruneExpired()
					h.accounts.PruneExpired()
				}
			}
		}(cfg.InboxCleanupInterval)
	}
	if cfg.InboxFlushInterval > 0 && strings.TrimSpace(cfg.InboxStateFile) != "" {
		h.bgWG.Add(1)
		go func(interval time.Duration) {
			defer h.bgWG.Done()
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-h.stopCh:
					return
				case <-ticker.C:
					_ = h.inbox.Flush()
				}
			}
		}(cfg.InboxFlushInterval)
	}
	return h, nil
}

func (h *Hub) Close() {
	h.closeOnce.Do(func() {
		close(h.stopCh)
	})
	h.bgWG.Wait()
	_ = h.inbox.Flush()
}

func (h *Hub) loadState() error {
	if h.cfg.StateFilePath == "" {
		return nil
	}
	raw, err := os.ReadFile(h.cfg.StateFilePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	var ps persistedState
	if err := json.Unmarshal(raw, &ps); err != nil {
		return fmt.Errorf("corrupt relay state file: %w", err)
	}
	for roomID, rec := range ps.Rooms {
		copied := RoomRecord{
			TokenHash: rec.TokenHash,
			CreatedAt: rec.CreatedAt,
			Members:   make(map[string]MemberRecord, len(rec.Members)),
		}
		for devID, m := range rec.Members {
			copied.Members[devID] = m
		}
		h.registry[roomID] = &copied
	}
	return nil
}

func (h *Hub) saveStateLocked() error {
	if h.cfg.StateFilePath == "" {
		return nil
	}
	ps := persistedState{
		Rooms: make(map[string]RoomRecord, len(h.registry)),
	}
	for roomID, rec := range h.registry {
		members := make(map[string]MemberRecord, len(rec.Members))
		for devID, m := range rec.Members {
			members[devID] = m
		}
		ps.Rooms[roomID] = RoomRecord{
			TokenHash: rec.TokenHash,
			Members:   members,
			CreatedAt: rec.CreatedAt,
		}
	}
	raw, err := json.MarshalIndent(ps, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile0600(h.cfg.StateFilePath, raw)
}

var (
	errInvalidRoomAuth     = errors.New("invalid room credentials")
	errDeviceAuthMismatch  = errors.New("device identity mismatch")
	errDeviceRevoked       = errors.New("device revoked from room")
	errServerCapacityLimit = errors.New("server capacity limit reached")
	errRoomCapacityLimit   = errors.New("room capacity limit reached")
)

func constantTimeHexEqual(aHex, bHex string) bool {
	if len(aHex) != len(bHex) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(aHex), []byte(bHex)) == 1
}

func (h *Hub) register(c *Client, roomTokenHash [32]byte) error {
	roomTokenHex := hex.EncodeToString(roomTokenHash[:])
	devAuthHex := hex.EncodeToString(c.deviceAuthHash[:])

	h.mu.Lock()
	reg, roomExists := h.registry[c.roomID]
	stateChanged := false

	if !roomExists {
		if len(h.registry) >= h.cfg.MaxRooms {
			h.mu.Unlock()
			return errServerCapacityLimit
		}
		reg = &RoomRecord{
			TokenHash: roomTokenHex,
			Members:   make(map[string]MemberRecord),
			CreatedAt: time.Now().UTC().Format(time.RFC3339),
		}
	} else {
		if !constantTimeHexEqual(reg.TokenHash, roomTokenHex) {
			h.mu.Unlock()
			return errInvalidRoomAuth
		}
	}

	prevMember, memberExists := reg.Members[c.info.DeviceID]
	updatedMember := prevMember
	if memberExists {
		if prevMember.Revoked {
			h.mu.Unlock()
			return errDeviceRevoked
		}
		if !constantTimeHexEqual(prevMember.DeviceAuthHash, devAuthHex) {
			h.mu.Unlock()
			return errDeviceAuthMismatch
		}
		if c.info.PublicKey != "" && prevMember.PublicKey != "" && prevMember.PublicKey != c.info.PublicKey {
			h.mu.Unlock()
			return errDeviceAuthMismatch
		}
		if c.info.PublicKey != "" && prevMember.PublicKey == "" {
			updatedMember.PublicKey = c.info.PublicKey
			stateChanged = true
		}
	} else {
		if len(reg.Members) >= h.cfg.MaxMembersPerRoom {
			h.mu.Unlock()
			return errRoomCapacityLimit
		}
		updatedMember = MemberRecord{
			DeviceAuthHash: devAuthHex,
			PublicKey:      c.info.PublicKey,
			RegisteredAt:   time.Now().UTC().Format(time.RFC3339),
		}
		stateChanged = true
	}

	sess, sessExists := h.sessions[c.roomID]
	var replaced *Client
	if sessExists {
		replaced = sess.clients[c.info.DeviceID]
	}
	if replaced == nil {
		if sessExists && len(sess.clients) >= h.cfg.MaxClientsPerRoom {
			h.mu.Unlock()
			return errRoomCapacityLimit
		}
		if h.totalSessions >= h.cfg.MaxTotalClients {
			h.mu.Unlock()
			return errServerCapacityLimit
		}
	}

	if !roomExists {
		stateChanged = true
		h.registry[c.roomID] = reg
	}
	reg.Members[c.info.DeviceID] = updatedMember

	if stateChanged {
		if err := h.saveStateLocked(); err != nil {
			// Undo in-memory registry changes so unpersisted admission is never acknowledged.
			if !roomExists {
				delete(h.registry, c.roomID)
			} else if !memberExists {
				delete(reg.Members, c.info.DeviceID)
			} else {
				reg.Members[c.info.DeviceID] = prevMember
			}
			h.mu.Unlock()
			return fmt.Errorf("failed to persist admission state: %w", err)
		}
	}

	if !sessExists {
		sess = &RoomSession{clients: make(map[string]*Client)}
		h.sessions[c.roomID] = sess
	}
	if replaced == nil {
		h.totalSessions++
	}
	sess.clients[c.info.DeviceID] = c
	h.mu.Unlock()

	if replaced != nil {
		replaced.abortAsync(websocket.StatusNormalClosure, "replaced by verified reconnect")
	}

	h.broadcastPeers(c.roomID)
	return nil
}

func (h *Hub) unregister(c *Client) {
	h.mu.Lock()
	// IMPORTANT: Do NOT delete h.registry[c.roomID] when all online sessions leave!
	// Room and member admission bindings persist across empty rooms and restarts.
	if sess, ok := h.sessions[c.roomID]; ok {
		if cur, exists := sess.clients[c.info.DeviceID]; exists && cur == c {
			delete(sess.clients, c.info.DeviceID)
			h.totalSessions--
		}
		if len(sess.clients) == 0 {
			delete(h.sessions, c.roomID)
		}
	}
	h.mu.Unlock()

	c.finalizeClose(websocket.StatusNormalClosure, "disconnected")
	h.broadcastPeers(c.roomID)
}

func (h *Hub) revokeMember(actor *Client, targetDeviceID string) error {
	h.mu.Lock()
	reg, ok := h.registry[actor.roomID]
	if !ok {
		h.mu.Unlock()
		return errInvalidRoomAuth
	}
	prev, exists := reg.Members[targetDeviceID]
	if !exists {
		h.mu.Unlock()
		return nil
	}
	updated := prev
	updated.Revoked = true
	reg.Members[targetDeviceID] = updated
	if err := h.saveStateLocked(); err != nil {
		reg.Members[targetDeviceID] = prev
		h.mu.Unlock()
		return err
	}

	var kicked *Client
	if sess, sok := h.sessions[actor.roomID]; sok {
		if target, online := sess.clients[targetDeviceID]; online {
			kicked = target
		}
	}
	// Lock order: h.mu -> inbox.mu. Purging while holding h.mu.Lock prevents any
	// concurrent relay() from storing an item for or from the revoked member.
	h.inbox.PurgeMember(actor.roomID, targetDeviceID)
	h.mu.Unlock()

	if kicked != nil {
		kicked.abortAsync(websocket.StatusPolicyViolation, "device revoked")
	}
	return nil
}

func (h *Hub) rotateRoomToken(actor *Client, newRoomToken string) error {
	if len(newRoomToken) < 16 || len(newRoomToken) > maxTokenLen {
		return errInvalidRoomAuth
	}
	sum := sha256.Sum256([]byte(newRoomToken))
	newHex := hex.EncodeToString(sum[:])

	h.mu.Lock()
	reg, ok := h.registry[actor.roomID]
	if !ok {
		h.mu.Unlock()
		return errInvalidRoomAuth
	}
	prevHex := reg.TokenHash
	reg.TokenHash = newHex
	if err := h.saveStateLocked(); err != nil {
		reg.TokenHash = prevHex
		h.mu.Unlock()
		return err
	}
	h.mu.Unlock()
	return nil
}

func (h *Hub) broadcastPeers(roomID string) {
	h.mu.RLock()
	sess, ok := h.sessions[roomID]
	if !ok {
		h.mu.RUnlock()
		return
	}
	peers := make([]PeerInfo, 0, len(sess.clients))
	clients := make([]*Client, 0, len(sess.clients))
	for _, client := range sess.clients {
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
	if err != nil || len(data) > 64*1024 {
		return
	}
	for _, client := range clients {
		client.enqueue(data)
	}
}

func (h *Hub) sendInboxAckToSender(sender *Client, env Envelope) {
	data, err := json.Marshal(env)
	if err != nil {
		return
	}
	sender.enqueue(data)
}

func (h *Hub) pushStoredInboxIfOnline(item InboxItem) {
	h.mu.RLock()
	var target *Client
	if sess, ok := h.sessions[item.RoomID]; ok {
		target = sess.clients[item.TargetDeviceID]
	}
	h.mu.RUnlock()
	if target == nil {
		return
	}
	inboxData, err := json.Marshal(Envelope{
		Type:            "inbox",
		ProtocolVersion: protocolVersion,
		RoomID:          item.RoomID,
		FromDeviceID:    item.FromDeviceID,
		TargetDeviceID:  item.TargetDeviceID,
		InboxID:         item.InboxID,
		StoredAt:        item.StoredAt,
		Payload:         item.Payload,
	})
	if err != nil {
		return
	}
	target.enqueue(inboxData)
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
	sess, ok := h.sessions[sender.roomID]
	if !ok {
		h.mu.RUnlock()
		return
	}
	targets := make([]*Client, 0, len(sess.clients))
	if env.TargetDeviceID != "" {
		if target, exists := sess.clients[env.TargetDeviceID]; exists && target != sender {
			targets = append(targets, target)
		}
	} else {
		for id, client := range sess.clients {
			if id != sender.info.DeviceID {
				targets = append(targets, client)
			}
		}
	}

	if len(targets) > 0 {
		h.mu.RUnlock()
		for _, target := range targets {
			target.enqueue(data)
		}
		return
	}

	if !env.StoreIfOffline {
		h.mu.RUnlock()
		return
	}
	if !validIdentifier(env.InboxID, 4, maxIDLen) {
		h.mu.RUnlock()
		h.sendInboxAckToSender(sender, Envelope{
			Type:            "inbox_rejected",
			ProtocolVersion: protocolVersion,
			InboxID:         env.InboxID,
			TargetDeviceID:  env.TargetDeviceID,
			Error:           "invalid_inbox_id",
		})
		return
	}

	// Lock order: h.mu -> inbox.mu. Check both sender and target are active
	// (non-revoked) room members and store while holding h.mu.RLock to eliminate TOCTOU.
	canStoreOffline := false
	if env.TargetDeviceID != "" && env.TargetDeviceID != sender.info.DeviceID {
		if reg, regOk := h.registry[sender.roomID]; regOk {
			senderMem, senderOk := reg.Members[sender.info.DeviceID]
			targetMem, targetOk := reg.Members[env.TargetDeviceID]
			if senderOk && !senderMem.Revoked && targetOk && !targetMem.Revoked {
				canStoreOffline = true
			}
		}
	}
	if !canStoreOffline {
		h.mu.RUnlock()
		h.sendInboxAckToSender(sender, Envelope{
			Type:            "inbox_rejected",
			ProtocolVersion: protocolVersion,
			InboxID:         env.InboxID,
			TargetDeviceID:  env.TargetDeviceID,
			Error:           errInboxNotMember.Error(),
		})
		return
	}

	storedAt, storeErr := h.inbox.Store(sender.roomID, sender.info.DeviceID, env.TargetDeviceID, env.InboxID, env.Payload)
	h.mu.RUnlock()

	if storeErr != nil {
		h.sendInboxAckToSender(sender, Envelope{
			Type:            "inbox_rejected",
			ProtocolVersion: protocolVersion,
			InboxID:         env.InboxID,
			TargetDeviceID:  env.TargetDeviceID,
			Error:           errInboxQuota.Error(),
		})
		return
	}

	// P2-9: Re-check if target came online right after Store and push immediately
	// before acknowledging inbox_stored to the sender.
	h.pushStoredInboxIfOnline(InboxItem{
		RoomID:         sender.roomID,
		FromDeviceID:   sender.info.DeviceID,
		TargetDeviceID: env.TargetDeviceID,
		InboxID:        env.InboxID,
		StoredAt:       storedAt,
		Payload:        env.Payload,
	})

	h.sendInboxAckToSender(sender, Envelope{
		Type:            "inbox_stored",
		ProtocolVersion: protocolVersion,
		InboxID:         env.InboxID,
		TargetDeviceID:  env.TargetDeviceID,
	})
}

func (h *Hub) deliverInbox(c *Client) {
	items := h.inbox.Snapshot(c.roomID, c.info.DeviceID)
	if len(items) == 0 {
		return
	}
	go func() {
		for _, item := range items {
			data, err := json.Marshal(Envelope{
				Type:            "inbox",
				ProtocolVersion: protocolVersion,
				RoomID:          item.RoomID,
				FromDeviceID:    item.FromDeviceID,
				TargetDeviceID:  item.TargetDeviceID,
				InboxID:         item.InboxID,
				StoredAt:        item.StoredAt,
				Payload:         item.Payload,
			})
			if err != nil {
				continue
			}
			if !c.enqueueWait(data) {
				return
			}
		}
	}()
}

func (h *Hub) ackInbox(c *Client, inboxID string) {
	h.inbox.Ack(c.roomID, c.info.DeviceID, inboxID)
}

func validIdentifier(s string, minLen, maxLen int) bool {
	if len(s) < minLen || len(s) > maxLen {
		return false
	}
	for _, r := range s {
		ok := (r >= 'a' && r <= 'z') ||
			(r >= 'A' && r <= 'Z') ||
			(r >= '0' && r <= '9') ||
			r == '-' || r == '_'
		if !ok {
			return false
		}
	}
	return true
}

func newMux(hub *Hub) *http.ServeMux {
	mux := http.NewServeMux()

	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":          "ok",
			"protocolVersion": protocolVersion,
			"time":            hub.now().UTC().Format(time.RFC3339),
		})
	})

	hub.accounts.registerRoutes(mux)

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RawQuery != "" {
			http.Error(w, "credentials must be sent in the post-upgrade auth frame", http.StatusBadRequest)
			return
		}
		if !hub.authLimiter.allow() {
			http.Error(w, "too many authentication attempts", http.StatusTooManyRequests)
			return
		}

		// Bound concurrent pre-auth / unauthenticated handshakes.
		select {
		case hub.pendingSem <- struct{}{}:
		default:
			http.Error(w, "server busy", http.StatusServiceUnavailable)
			return
		}
		pendingReleased := false
		releasePending := func() {
			if !pendingReleased {
				pendingReleased = true
				<-hub.pendingSem
			}
		}
		defer releasePending()

		// Preserve coder/websocket's default Origin verification when an Origin
		// header is present (native mobile/desktop clients omit Origin, which
		// coder/websocket permits by default).
		acceptOpts := &websocket.AcceptOptions{}
		if len(hub.cfg.AllowedOriginGlobs) > 0 {
			acceptOpts.OriginPatterns = hub.cfg.AllowedOriginGlobs
		}

		conn, err := websocket.Accept(w, r, acceptOpts)
		if err != nil {
			return
		}

		// Tight read limit (8 KiB) strictly for the initial authentication frame.
		conn.SetReadLimit(8 * 1024)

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
		publicKey := strings.TrimSpace(authEnv.PublicKey)
		deviceName := strings.TrimSpace(authEnv.DeviceName)
		platform := strings.TrimSpace(authEnv.Platform)

		if !validIdentifier(roomID, 4, maxIDLen) ||
			!validIdentifier(deviceID, 4, maxIDLen) ||
			len(roomToken) < 16 || len(roomToken) > maxTokenLen ||
			len(deviceAuth) < 16 || len(deviceAuth) > maxTokenLen ||
			len(publicKey) > maxTokenLen ||
			!utf8.ValidString(deviceName) ||
			utf8.RuneCountInString(deviceName) > maxNameLen ||
			len(deviceName) > maxNameLen*4 ||
			len(platform) > maxPlatformLen {
			_ = conn.Close(websocket.StatusPolicyViolation, "invalid auth field bounds")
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
				PublicKey:  publicKey,
				JoinedAt:   hub.now().UTC().Format(time.RFC3339),
			},
			deviceAuthHash: sha256.Sum256([]byte(deviceAuth)),
			conn:           conn,
			sendCh:         make(chan []byte, hub.cfg.SendQueueSize),
			ctx:            clientCtx,
			cancel:         clientCancel,
			limiter:        newTokenBucketWithClock(hub.cfg.RateLimitPerSec, hub.cfg.RateBurst, hub.now),
			maxQBytes:      hub.cfg.SendQueueMaxBytes,
			onBeforeWrite:  hub.cfg.onBeforeWrite,
		}

		roomTokenHash := sha256.Sum256([]byte(roomToken))
		if err := hub.register(client, roomTokenHash); err != nil {
			clientCancel()
			reason := "registration rejected"
			switch {
			case errors.Is(err, errInvalidRoomAuth),
				errors.Is(err, errDeviceAuthMismatch),
				errors.Is(err, errDeviceRevoked),
				errors.Is(err, errRoomCapacityLimit),
				errors.Is(err, errServerCapacityLimit):
				reason = err.Error()
			default:
				log.Printf("relay registration error: %v", err)
				reason = "admission persistence failed"
			}
			_ = conn.Close(websocket.StatusPolicyViolation, reason)
			return
		}

		// Auth succeeded: release pre-auth semaphore and raise frame limit for relays.
		releasePending()
		conn.SetReadLimit(hub.cfg.MaxMessageBytes)

		go client.writeLoop(hub.cfg.WriteTimeout, hub.cfg.PingInterval)
		hub.deliverInbox(client)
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
				client.abortAsync(websocket.StatusPolicyViolation, "rate limit exceeded")
				return
			}

			var env Envelope
			if err := json.Unmarshal(payload, &env); err != nil {
				continue
			}
			if env.ProtocolVersion != protocolVersion {
				continue
			}
			switch env.Type {
			case "relay":
				if len(env.Payload) > 0 && (env.TargetDeviceID == "" || validIdentifier(env.TargetDeviceID, 4, maxIDLen)) {
					hub.relay(client, env)
				}
			case "inbox_ack":
				if validIdentifier(env.InboxID, 4, maxIDLen) {
					hub.ackInbox(client, env.InboxID)
				}
			case "revoke":
				if validIdentifier(env.RevokeDeviceID, 4, maxIDLen) {
					_ = hub.revokeMember(client, env.RevokeDeviceID)
				}
			case "rotate_token":
				if env.RotateRoomToken != "" {
					_ = hub.rotateRoomToken(client, env.RotateRoomToken)
				}
			}
		}
	})

	return mux
}

type ServerRuntimeConfig struct {
	ListenAddr       string
	TLSCertFile      string
	TLSKeyFile       string
	AllowInsecureWS  bool
	AllowedOrigins   []string
	StateFilePath    string
}

func validateServerRuntimeConfig(cfg ServerRuntimeConfig) error {
	hasCert := strings.TrimSpace(cfg.TLSCertFile) != ""
	hasKey := strings.TrimSpace(cfg.TLSKeyFile) != ""
	if hasCert != hasKey {
		return errors.New("partial TLS configuration: both TLS_CERT_FILE and TLS_KEY_FILE must be provided together")
	}
	if hasCert && hasKey {
		return nil
	}
	// Plaintext listener: require loopback bind unless ALLOW_INSECURE_WS=true is explicitly set
	// (e.g., when running behind a trusted reverse proxy on a private Docker network).
	host, _, err := net.SplitHostPort(cfg.ListenAddr)
	if err != nil {
		return fmt.Errorf("invalid LISTEN_ADDR %q: %w", cfg.ListenAddr, err)
	}
	ip := net.ParseIP(host)
	isLoopback := host == "localhost" || (ip != nil && ip.IsLoopback())
	if !isLoopback && !cfg.AllowInsecureWS {
		return errors.New(
			"refusing to expose plaintext WS on non-loopback address: configure TLS_CERT_FILE + TLS_KEY_FILE, " +
				"bind LISTEN_ADDR=127.0.0.1:8080 behind a local TLS reverse proxy, or set ALLOW_INSECURE_WS=true on an isolated private network",
		)
	}
	return nil
}

func main() {
	listenAddr := strings.TrimSpace(os.Getenv("LISTEN_ADDR"))
	if listenAddr == "" {
		port := strings.TrimSpace(os.Getenv("PORT"))
		if port == "" {
			port = "8080"
		}
		if os.Getenv("TLS_CERT_FILE") != "" || os.Getenv("ALLOW_INSECURE_WS") == "true" {
			listenAddr = ":" + port
		} else {
			// Safe default when TLS is not configured: bind loopback only.
			listenAddr = "127.0.0.1:" + port
		}
	}

	rtCfg := ServerRuntimeConfig{
		ListenAddr:      listenAddr,
		TLSCertFile:     os.Getenv("TLS_CERT_FILE"),
		TLSKeyFile:      os.Getenv("TLS_KEY_FILE"),
		AllowInsecureWS: os.Getenv("ALLOW_INSECURE_WS") == "true",
		StateFilePath:   os.Getenv("STATE_FILE"),
	}
	if origins := strings.TrimSpace(os.Getenv("ALLOWED_ORIGINS")); origins != "" {
		rtCfg.AllowedOrigins = strings.Split(origins, ",")
	}
	if err := validateServerRuntimeConfig(rtCfg); err != nil {
		log.Fatal(err)
	}

	hubCfg := DefaultHubConfig()
	hubCfg.StateFilePath = rtCfg.StateFilePath
	hubCfg.AllowedOriginGlobs = rtCfg.AllowedOrigins
	hubCfg.InboxCleanupInterval = 10 * time.Minute

	hub, err := NewHub(hubCfg)
	if err != nil {
		log.Fatal(err)
	}
	defer hub.Close()

	srv := &http.Server{
		Addr:              rtCfg.ListenAddr,
		Handler:           newMux(hub),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	sigCtx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	errCh := make(chan error, 1)
	go func() {
		if rtCfg.TLSCertFile != "" {
			log.Printf("FOTA relay server (TLS/WSS) listening on %s", srv.Addr)
			errCh <- srv.ListenAndServeTLS(rtCfg.TLSCertFile, rtCfg.TLSKeyFile)
			return
		}
		log.Printf("FOTA relay server listening on %s (plaintext behind local/private TLS terminator)", srv.Addr)
		errCh <- srv.ListenAndServe()
	}()

	select {
	case err := <-errCh:
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			hub.Close()
			log.Fatal(err)
		}
	case <-sigCtx.Done():
		log.Printf("FOTA relay server shutting down...")
		shutCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}
}
