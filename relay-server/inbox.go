package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	defaultInboxTTL           = 72 * time.Hour
	defaultInboxFlushInterval = 2 * time.Second
	inboxMaxItemsPerRecipient = 100
	inboxMaxBytesPerRecipient = 4 * 1024 * 1024   // 4 MiB
	inboxMaxBytesPerRoom      = 32 * 1024 * 1024  // 32 MiB
	inboxMaxGlobalBytes       = 256 * 1024 * 1024 // 256 MiB
	inboxMaxItemBytes         = 64 * 1024         // 64 KiB
)

var (
	errInboxQuota     = errors.New("quota")
	errInboxNotMember = errors.New("not_member")
)

type InboxItem struct {
	RoomID         string          `json:"roomId"`
	FromDeviceID   string          `json:"fromDeviceId"`
	TargetDeviceID string          `json:"targetDeviceId"`
	InboxID        string          `json:"inboxId"`
	StoredAt       string          `json:"storedAt"`
	Payload        json.RawMessage `json:"payload"`
}

type inboxKey struct {
	roomID         string
	targetDeviceID string
}

type recipientQueue struct {
	items []InboxItem
	bytes int64
}

type persistedInboxState struct {
	Items []InboxItem `json:"items"`
}

type InboxStore struct {
	mu                   sync.Mutex
	flushMu              sync.Mutex
	queues               map[inboxKey]*recipientQueue
	roomBytes            map[string]int64
	totalBytes           int64
	dirty                bool
	ttl                  time.Duration
	maxItemsPerRecipient int
	maxBytesPerRecipient int64
	maxBytesPerRoom      int64
	maxGlobalBytes       int64
	maxItemBytes         int
	stateFilePath        string
	now                  func() time.Time
	writeFile            func(path string, data []byte) error
}

func newInboxStore(cfg HubConfig) (*InboxStore, error) {
	nowFn := cfg.now
	if nowFn == nil {
		nowFn = time.Now
	}
	ttl := cfg.InboxTTL
	if ttl <= 0 {
		ttl = defaultInboxTTL
	}
	maxItems := cfg.InboxMaxItemsPerRecipient
	if maxItems <= 0 {
		maxItems = inboxMaxItemsPerRecipient
	}
	maxBytesPerRecip := cfg.InboxMaxBytesPerRecipient
	if maxBytesPerRecip <= 0 {
		maxBytesPerRecip = inboxMaxBytesPerRecipient
	}
	maxBytesPerRoom := cfg.InboxMaxBytesPerRoom
	if maxBytesPerRoom <= 0 {
		maxBytesPerRoom = inboxMaxBytesPerRoom
	}
	maxGlobal := cfg.InboxMaxGlobalBytes
	if maxGlobal <= 0 {
		maxGlobal = inboxMaxGlobalBytes
	}
	maxItem := cfg.InboxMaxItemBytes
	if maxItem <= 0 {
		maxItem = inboxMaxItemBytes
	}

	s := &InboxStore{
		queues:               make(map[inboxKey]*recipientQueue),
		roomBytes:            make(map[string]int64),
		ttl:                  ttl,
		maxItemsPerRecipient: maxItems,
		maxBytesPerRecipient: maxBytesPerRecip,
		maxBytesPerRoom:      maxBytesPerRoom,
		maxGlobalBytes:       maxGlobal,
		maxItemBytes:         maxItem,
		stateFilePath:        strings.TrimSpace(cfg.InboxStateFile),
		now:                  nowFn,
		writeFile:            atomicWriteFile0600,
	}
	if err := s.loadState(); err != nil {
		return nil, err
	}
	return s, nil
}

func compactRawJSON(raw json.RawMessage) json.RawMessage {
	var buf bytes.Buffer
	if err := json.Compact(&buf, raw); err == nil {
		return json.RawMessage(buf.Bytes())
	}
	cp := make([]byte, len(raw))
	copy(cp, raw)
	return json.RawMessage(cp)
}

func (s *InboxStore) loadState() error {
	if s.stateFilePath == "" {
		return nil
	}
	raw, err := os.ReadFile(s.stateFilePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	var ps persistedInboxState
	if err := json.Unmarshal(raw, &ps); err != nil {
		return fmt.Errorf("corrupt inbox state file: %w", err)
	}
	now := s.now()
	for _, item := range ps.Items {
		if s.isExpired(item.StoredAt, now) {
			s.dirty = true
			continue
		}
		key := inboxKey{roomID: item.RoomID, targetDeviceID: item.TargetDeviceID}
		q, ok := s.queues[key]
		if !ok {
			q = &recipientQueue{}
			s.queues[key] = q
		}
		item.Payload = compactRawJSON(item.Payload)
		q.items = append(q.items, item)
		sz := int64(len(item.Payload))
		q.bytes += sz
		s.roomBytes[item.RoomID] += sz
		s.totalBytes += sz
	}
	return nil
}

func (s *InboxStore) Flush() error {
	s.flushMu.Lock()
	defer s.flushMu.Unlock()

	s.mu.Lock()
	if !s.dirty || s.stateFilePath == "" {
		s.mu.Unlock()
		return nil
	}
	totalItems := 0
	for _, q := range s.queues {
		totalItems += len(q.items)
	}
	items := make([]InboxItem, 0, totalItems)
	for _, q := range s.queues {
		items = append(items, q.items...)
	}
	stateFilePath := s.stateFilePath
	writeFn := s.writeFile
	s.dirty = false
	s.mu.Unlock()

	raw, err := json.Marshal(persistedInboxState{Items: items})
	if err != nil {
		s.mu.Lock()
		s.dirty = true
		s.mu.Unlock()
		log.Printf("inbox state flush failed: %v", err)
		return err
	}
	if err := writeFn(stateFilePath, raw); err != nil {
		s.mu.Lock()
		s.dirty = true
		s.mu.Unlock()
		log.Printf("inbox state flush failed: %v", err)
		return err
	}
	return nil
}

func (s *InboxStore) isExpired(storedAtStr string, now time.Time) bool {
	storedAt, err := time.Parse(time.RFC3339, storedAtStr)
	if err != nil {
		return true
	}
	return now.Sub(storedAt) >= s.ttl
}

func (s *InboxStore) subRoomBytesLocked(roomID string, delta int64) {
	if delta <= 0 {
		return
	}
	rem := s.roomBytes[roomID] - delta
	if rem <= 0 {
		delete(s.roomBytes, roomID)
	} else {
		s.roomBytes[roomID] = rem
	}
}

func (s *InboxStore) pruneQueueLocked(key inboxKey, now time.Time) int {
	q, ok := s.queues[key]
	if !ok {
		return 0
	}
	removed := 0
	kept := q.items[:0]
	var newBytes int64
	for _, item := range q.items {
		if s.isExpired(item.StoredAt, now) {
			removed++
			continue
		}
		kept = append(kept, item)
		newBytes += int64(len(item.Payload))
	}
	if removed == 0 {
		return 0
	}
	delta := q.bytes - newBytes
	s.totalBytes -= delta
	s.subRoomBytesLocked(key.roomID, delta)
	q.bytes = newBytes
	if len(kept) == 0 {
		delete(s.queues, key)
	} else {
		q.items = kept
	}
	s.dirty = true
	return removed
}

func (s *InboxStore) pruneAllLocked(now time.Time) int {
	totalRemoved := 0
	for key := range s.queues {
		totalRemoved += s.pruneQueueLocked(key, now)
	}
	return totalRemoved
}

func (s *InboxStore) Store(roomID, fromDeviceID, targetDeviceID, inboxID string, payload json.RawMessage) (string, error) {
	if len(payload) == 0 || len(payload) > s.maxItemBytes {
		return "", errInboxQuota
	}
	compactPayload := compactRawJSON(payload)
	if len(compactPayload) == 0 || len(compactPayload) > s.maxItemBytes {
		return "", errInboxQuota
	}
	now := s.now()
	key := inboxKey{roomID: roomID, targetDeviceID: targetDeviceID}

	s.mu.Lock()
	defer s.mu.Unlock()

	s.pruneQueueLocked(key, now)
	q := s.queues[key]
	if q != nil {
		for _, existing := range q.items {
			if existing.InboxID == inboxID {
				if existing.FromDeviceID == fromDeviceID {
					return existing.StoredAt, nil
				}
				return "", errInboxQuota
			}
		}
	}

	sz := int64(len(compactPayload))
	if s.totalBytes+sz > s.maxGlobalBytes || s.roomBytes[roomID]+sz > s.maxBytesPerRoom {
		s.pruneAllLocked(now)
	}
	q = s.queues[key]
	if q != nil {
		if len(q.items) >= s.maxItemsPerRecipient || q.bytes+sz > s.maxBytesPerRecipient {
			return "", errInboxQuota
		}
	} else if s.maxItemsPerRecipient <= 0 || sz > s.maxBytesPerRecipient {
		return "", errInboxQuota
	}
	if s.roomBytes[roomID]+sz > s.maxBytesPerRoom {
		return "", errInboxQuota
	}
	if s.totalBytes+sz > s.maxGlobalBytes {
		return "", errInboxQuota
	}

	storedAt := now.UTC().Format(time.RFC3339)
	item := InboxItem{
		RoomID:         roomID,
		FromDeviceID:   fromDeviceID,
		TargetDeviceID: targetDeviceID,
		InboxID:        inboxID,
		StoredAt:       storedAt,
		Payload:        compactPayload,
	}

	if q == nil {
		q = &recipientQueue{}
		s.queues[key] = q
	}
	q.items = append(q.items, item)
	q.bytes += sz
	s.roomBytes[roomID] += sz
	s.totalBytes += sz
	s.dirty = true
	return storedAt, nil
}

func (s *InboxStore) Snapshot(roomID, targetDeviceID string) []InboxItem {
	now := s.now()
	key := inboxKey{roomID: roomID, targetDeviceID: targetDeviceID}

	s.mu.Lock()
	defer s.mu.Unlock()

	s.pruneQueueLocked(key, now)
	q, ok := s.queues[key]
	if !ok || len(q.items) == 0 {
		return nil
	}
	out := make([]InboxItem, len(q.items))
	copy(out, q.items)
	return out
}

func (s *InboxStore) Ack(roomID, targetDeviceID, inboxID string) bool {
	now := s.now()
	key := inboxKey{roomID: roomID, targetDeviceID: targetDeviceID}

	s.mu.Lock()
	defer s.mu.Unlock()

	s.pruneQueueLocked(key, now)
	q, ok := s.queues[key]
	if !ok {
		return false
	}

	removed := false
	kept := q.items[:0]
	for _, item := range q.items {
		if !removed && item.InboxID == inboxID {
			sz := int64(len(item.Payload))
			q.bytes -= sz
			s.subRoomBytesLocked(roomID, sz)
			s.totalBytes -= sz
			removed = true
			continue
		}
		kept = append(kept, item)
	}
	if len(kept) == 0 {
		delete(s.queues, key)
	} else {
		q.items = kept
	}
	if removed {
		s.dirty = true
	}
	return removed
}

func (s *InboxStore) PurgeMember(roomID, deviceID string) {
	s.mu.Lock()
	defer s.mu.Unlock()

	changed := false
	// 1. Delete recipient's own inbox in this room.
	targetKey := inboxKey{roomID: roomID, targetDeviceID: deviceID}
	if q, ok := s.queues[targetKey]; ok {
		s.totalBytes -= q.bytes
		s.subRoomBytesLocked(roomID, q.bytes)
		delete(s.queues, targetKey)
		changed = true
	}

	// 2. Delete all items sent by this device in this room.
	for key, q := range s.queues {
		if key.roomID != roomID {
			continue
		}
		kept := q.items[:0]
		var newBytes int64
		itemRemoved := false
		for _, item := range q.items {
			if item.FromDeviceID == deviceID {
				itemRemoved = true
				continue
			}
			kept = append(kept, item)
			newBytes += int64(len(item.Payload))
		}
		if itemRemoved {
			delta := q.bytes - newBytes
			s.totalBytes -= delta
			s.subRoomBytesLocked(roomID, delta)
			q.bytes = newBytes
			changed = true
			if len(kept) == 0 {
				delete(s.queues, key)
			} else {
				q.items = kept
			}
		}
	}

	if changed {
		s.dirty = true
	}
}

func (s *InboxStore) PruneExpired() int {
	s.mu.Lock()
	defer s.mu.Unlock()

	return s.pruneAllLocked(s.now())
}
