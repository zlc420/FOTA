package main

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	wsGUID          = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
	maxFramePayload = 10 * 1024 * 1024 // 10 MiB per relay frame
)

type PeerInfo struct {
	DeviceID   string `json:"deviceId"`
	DeviceName string `json:"deviceName"`
	Platform   string `json:"platform"`
	JoinedAt   string `json:"joinedAt"`
}

type Envelope struct {
	Type           string          `json:"type"`
	RoomID         string          `json:"roomId,omitempty"`
	FromDeviceID   string          `json:"fromDeviceId,omitempty"`
	TargetDeviceID string          `json:"targetDeviceId,omitempty"`
	Peers          []PeerInfo      `json:"peers,omitempty"`
	Payload        json.RawMessage `json:"payload,omitempty"`
}

type Client struct {
	roomID   string
	info     PeerInfo
	conn     net.Conn
	br       *bufio.Reader
	writeMu  sync.Mutex
	closed   bool
	closedMu sync.Mutex
}

func (c *Client) sendJSON(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return c.writeFrame(0x1, data)
}

func (c *Client) writeFrame(opcode byte, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()

	header := make([]byte, 0, 10)
	header = append(header, 0x80|opcode)
	length := len(payload)
	switch {
	case length <= 125:
		header = append(header, byte(length))
	case length <= 65535:
		header = append(header, 126, byte(length>>8), byte(length))
	default:
		header = append(header, 127)
		var buf [8]byte
		binary.BigEndian.PutUint64(buf[:], uint64(length))
		header = append(header, buf[:]...)
	}

	if _, err := c.conn.Write(header); err != nil {
		return err
	}
	if length > 0 {
		if _, err := c.conn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (c *Client) readFrame() (byte, []byte, error) {
	var hdr [2]byte
	if _, err := io.ReadFull(c.br, hdr[:]); err != nil {
		return 0, nil, err
	}
	opcode := hdr[0] & 0x0F
	masked := (hdr[1] & 0x80) != 0
	length := uint64(hdr[1] & 0x7F)

	switch length {
	case 126:
		var ext [2]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return 0, nil, err
		}
		length = uint64(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		if _, err := io.ReadFull(c.br, ext[:]); err != nil {
			return 0, nil, err
		}
		length = binary.BigEndian.Uint64(ext[:])
	}

	if length > maxFramePayload {
		return 0, nil, fmt.Errorf("frame too large: %d bytes", length)
	}

	var maskKey [4]byte
	if masked {
		if _, err := io.ReadFull(c.br, maskKey[:]); err != nil {
			return 0, nil, err
		}
	}

	payload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(c.br, payload); err != nil {
			return 0, nil, err
		}
	}

	if masked {
		for i := range payload {
			payload[i] ^= maskKey[i%4]
		}
	}

	return opcode, payload, nil
}

func (c *Client) close() {
	c.closedMu.Lock()
	if c.closed {
		c.closedMu.Unlock()
		return
	}
	c.closed = true
	c.closedMu.Unlock()
	_ = c.conn.Close()
}

type Hub struct {
	mu    sync.RWMutex
	rooms map[string]map[string]*Client
}

func NewHub() *Hub {
	return &Hub{
		rooms: make(map[string]map[string]*Client),
	}
}

func (h *Hub) register(c *Client) {
	h.mu.Lock()
	room, ok := h.rooms[c.roomID]
	if !ok {
		room = make(map[string]*Client)
		h.rooms[c.roomID] = room
	}
	if old, exists := room[c.info.DeviceID]; exists {
		old.close()
	}
	room[c.info.DeviceID] = c
	h.mu.Unlock()

	h.broadcastPeers(c.roomID)
}

func (h *Hub) unregister(c *Client) {
	h.mu.Lock()
	if room, ok := h.rooms[c.roomID]; ok {
		if cur, exists := room[c.info.DeviceID]; exists && cur == c {
			delete(room, c.info.DeviceID)
		}
		if len(room) == 0 {
			delete(h.rooms, c.roomID)
		}
	}
	h.mu.Unlock()
	c.close()

	h.broadcastPeers(c.roomID)
}

func (h *Hub) broadcastPeers(roomID string) {
	h.mu.RLock()
	room := h.rooms[roomID]
	peers := make([]PeerInfo, 0, len(room))
	clients := make([]*Client, 0, len(room))
	for _, client := range room {
		peers = append(peers, client.info)
		clients = append(clients, client)
	}
	h.mu.RUnlock()

	msg := Envelope{
		Type:   "peers",
		RoomID: roomID,
		Peers:  peers,
	}
	for _, client := range clients {
		_ = client.sendJSON(msg)
	}
}

func (h *Hub) relay(sender *Client, env Envelope) {
	env.Type = "relay"
	env.RoomID = sender.roomID
	env.FromDeviceID = sender.info.DeviceID

	h.mu.RLock()
	room := h.rooms[sender.roomID]
	targets := make([]*Client, 0, len(room))
	if env.TargetDeviceID != "" {
		if target, ok := room[env.TargetDeviceID]; ok && target != sender {
			targets = append(targets, target)
		}
	} else {
		for id, client := range room {
			if id != sender.info.DeviceID {
				targets = append(targets, client)
			}
		}
	}
	h.mu.RUnlock()

	for _, target := range targets {
		_ = target.sendJSON(env)
	}
}

func computeAcceptKey(key string) string {
	sum := sha1.Sum([]byte(key + wsGUID))
	return base64.StdEncoding.EncodeToString(sum[:])
}

func upgradeWebSocket(w http.ResponseWriter, r *http.Request) (net.Conn, *bufio.Reader, error) {
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
		return nil, nil, errors.New("missing websocket upgrade header")
	}
	key := r.Header.Get("Sec-WebSocket-Key")
	if key == "" {
		return nil, nil, errors.New("missing Sec-WebSocket-Key")
	}
	hj, ok := w.(http.Hijacker)
	if !ok {
		return nil, nil, errors.New("hijacking not supported")
	}
	conn, rw, err := hj.Hijack()
	if err != nil {
		return nil, nil, err
	}

	accept := computeAcceptKey(key)
	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
	if _, err := rw.WriteString(resp); err != nil {
		_ = conn.Close()
		return nil, nil, err
	}
	if err := rw.Flush(); err != nil {
		_ = conn.Close()
		return nil, nil, err
	}
	return conn, rw.Reader, nil
}

func newMux(hub *Hub) *http.ServeMux {
	mux := http.NewServeMux()

	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status": "ok",
			"time":   time.Now().UTC().Format(time.RFC3339),
		})
	})

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		roomID := strings.TrimSpace(q.Get("room"))
		deviceID := strings.TrimSpace(q.Get("deviceId"))
		deviceName := strings.TrimSpace(q.Get("deviceName"))
		platform := strings.TrimSpace(q.Get("platform"))

		if roomID == "" || deviceID == "" {
			http.Error(w, "room and deviceId query parameters are required", http.StatusBadRequest)
			return
		}
		if deviceName == "" {
			deviceName = deviceID
		}
		if platform == "" {
			platform = "unknown"
		}

		conn, br, err := upgradeWebSocket(w, r)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}

		client := &Client{
			roomID: roomID,
			info: PeerInfo{
				DeviceID:   deviceID,
				DeviceName: deviceName,
				Platform:   platform,
				JoinedAt:   time.Now().UTC().Format(time.RFC3339),
			},
			conn: conn,
			br:   br,
		}

		hub.register(client)
		defer hub.unregister(client)

		for {
			opcode, payload, err := client.readFrame()
			if err != nil {
				return
			}
			switch opcode {
			case 0x8: // close
				_ = client.writeFrame(0x8, nil)
				return
			case 0x9: // ping
				_ = client.writeFrame(0xA, payload)
			case 0xA: // pong
				continue
			case 0x1, 0x2:
				var env Envelope
				if err := json.Unmarshal(payload, &env); err != nil {
					continue
				}
				if env.Type == "relay" {
					hub.relay(client, env)
				}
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
	hub := NewHub()
	addr := ":" + port
	log.Printf("FOTA relay server listening on %s", addr)
	if err := http.ListenAndServe(addr, newMux(hub)); err != nil {
		log.Fatal(err)
	}
}
