package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math/big"
	"mime"
	"net"
	"net/http"
	"net/smtp"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	accountMaxBodyBytes     = 16 * 1024
	accountCodeTTL          = 10 * time.Minute
	accountCodeMaxAttempts  = 5
	accountEmailCooldown    = 60 * time.Second
	accountEmailDailyCap    = 10
	accountTokenTTL         = 90 * 24 * time.Hour
	accountMaxDevices       = 16
	accountInviteTTL        = 30 * time.Minute
	accountMaxInvitesPerDev = 8
	accountMaxCiphertextLen = 8 * 1024
	accountMaxIPLimiters    = 10000
	accountIPRatePerSec     = 5.0 / 60.0 // 5 requests per minute sustained
	accountIPBurst          = 10.0
	accountIPIdleTTL        = 1 * time.Hour
	accountMaxKeyLen        = 256
)

type SMTPConfig struct {
	Host string
	Port string
	User string
	Pass string
	From string
}

func (c SMTPConfig) configured() bool {
	return strings.TrimSpace(c.Host) != "" && strings.TrimSpace(c.From) != ""
}

type AccountDeviceRecord struct {
	DeviceID       string `json:"deviceId"`
	DeviceName     string `json:"deviceName"`
	Platform       string `json:"platform"`
	PublicKey      string `json:"publicKey,omitempty"`
	AgreementKey   string `json:"agreementKey,omitempty"`
	LastSeen       string `json:"lastSeen"`
	TokenHash      string `json:"tokenHash"`
	TokenExpiresAt string `json:"tokenExpiresAt"`
}

type AccountDeviceView struct {
	DeviceID     string `json:"deviceId"`
	DeviceName   string `json:"deviceName"`
	Platform     string `json:"platform"`
	PublicKey    string `json:"publicKey,omitempty"`
	AgreementKey string `json:"agreementKey,omitempty"`
	LastSeen     string `json:"lastSeen"`
}

type AccountInviteRecord struct {
	FromDeviceID string `json:"fromDeviceId"`
	Ciphertext   string `json:"ciphertext"`
	Nonce        string `json:"nonce"`
	CreatedAtMs  int64  `json:"createdAtMs"`
	StoredAt     string `json:"storedAt"`
}

type AccountInviteView struct {
	FromDeviceID string `json:"fromDeviceId"`
	Ciphertext   string `json:"ciphertext"`
	Nonce        string `json:"nonce"`
	CreatedAtMs  int64  `json:"createdAtMs"`
}

type AccountRecord struct {
	AccountID string                           `json:"accountId"`
	Devices   map[string]AccountDeviceRecord   `json:"devices"`
	Invites   map[string][]AccountInviteRecord `json:"invites,omitempty"`
}

type persistedAccountState struct {
	Accounts map[string]AccountRecord `json:"accounts"`
}

type pendingCodeRecord struct {
	mac       []byte
	expiresAt time.Time
	attempts  int
}

type emailRateRecord struct {
	lastSent  time.Time
	sentTimes []time.Time
}

type ipLimiterEntry struct {
	bucket   *tokenBucket
	lastUsed time.Time
}

type tokenOwner struct {
	accountID string
	deviceID  string
}

type AccountStore struct {
	mu             sync.Mutex
	serverKey      []byte
	stateFilePath  string
	smtpCfg        SMTPConfig
	sendMail       func(to, code string) error
	now            func() time.Time
	maxIPLimiters  int
	trustedProxies []*net.IPNet

	accounts     map[string]*AccountRecord
	tokenIndex   map[string]tokenOwner
	pendingCodes map[string]*pendingCodeRecord
	emailRates   map[string]*emailRateRecord
	ipLimiters   map[string]*ipLimiterEntry
}

func parseTrustedProxyCIDRs(raw []string) ([]*net.IPNet, error) {
	var nets []*net.IPNet
	for _, entry := range raw {
		s := strings.TrimSpace(entry)
		if s == "" {
			continue
		}
		if !strings.Contains(s, "/") {
			ip := net.ParseIP(s)
			if ip == nil {
				return nil, fmt.Errorf("invalid TRUSTED_PROXY_CIDRS entry %q", s)
			}
			if ip4 := ip.To4(); ip4 != nil {
				s = ip4.String() + "/32"
			} else {
				s = ip.String() + "/128"
			}
		}
		_, ipNet, err := net.ParseCIDR(s)
		if err != nil {
			return nil, fmt.Errorf("invalid TRUSTED_PROXY_CIDRS entry %q: %w", s, err)
		}
		nets = append(nets, ipNet)
	}
	return nets, nil
}

func newAccountStore(cfg HubConfig) (*AccountStore, error) {
	nowFn := cfg.now
	if nowFn == nil {
		nowFn = time.Now
	}
	trustedProxies, err := parseTrustedProxyCIDRs(cfg.TrustedProxyCIDRs)
	if err != nil {
		return nil, err
	}
	stateFilePath := strings.TrimSpace(cfg.AccountStateFile)
	serverKeyFile := strings.TrimSpace(cfg.ServerKeyFile)
	if stateFilePath != "" && serverKeyFile == "" {
		serverKeyFile = filepath.Join(filepath.Dir(stateFilePath), "server.key")
	}
	serverKey, err := loadOrGenerateServerKey(serverKeyFile)
	if err != nil {
		return nil, err
	}

	s := &AccountStore{
		serverKey:     serverKey,
		stateFilePath: stateFilePath,
		smtpCfg: SMTPConfig{
			Host: strings.TrimSpace(cfg.SMTPHost),
			Port: strings.TrimSpace(cfg.SMTPPort),
			User: strings.TrimSpace(cfg.SMTPUser),
			Pass: cfg.SMTPPass,
			From: strings.TrimSpace(cfg.SMTPFrom),
		},
		sendMail:       cfg.sendMail,
		now:            nowFn,
		maxIPLimiters:  accountMaxIPLimiters,
		trustedProxies: trustedProxies,
		accounts:       make(map[string]*AccountRecord),
		tokenIndex:     make(map[string]tokenOwner),
		pendingCodes:   make(map[string]*pendingCodeRecord),
		emailRates:     make(map[string]*emailRateRecord),
		ipLimiters:     make(map[string]*ipLimiterEntry),
	}
	if err := s.loadState(); err != nil {
		return nil, err
	}
	return s, nil
}

func loadOrGenerateServerKey(path string) ([]byte, error) {
	path = strings.TrimSpace(path)
	if path != "" {
		raw, err := os.ReadFile(path)
		if err == nil {
			trimmed := strings.TrimSpace(string(raw))
			if len(trimmed) == 64 {
				if decoded, decErr := hex.DecodeString(trimmed); decErr == nil && len(decoded) == 32 {
					return decoded, nil
				}
			}
			if len(raw) == 32 {
				return raw, nil
			}
			return nil, errors.New("corrupt server key file")
		}
		if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
	}

	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return nil, fmt.Errorf("generate server key: %w", err)
	}
	if path != "" {
		if err := atomicWriteFile0600(path, []byte(hex.EncodeToString(key)+"\n")); err != nil {
			return nil, fmt.Errorf("persist server key: %w", err)
		}
	}
	return key, nil
}

func atomicWriteFile0600(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tmpName := f.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func (s *AccountStore) loadState() error {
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
	var ps persistedAccountState
	if err := json.Unmarshal(raw, &ps); err != nil {
		return fmt.Errorf("corrupt account state file: %w", err)
	}
	for accID, rec := range ps.Accounts {
		copied := &AccountRecord{
			AccountID: accID,
			Devices:   make(map[string]AccountDeviceRecord, len(rec.Devices)),
			Invites:   make(map[string][]AccountInviteRecord, len(rec.Invites)),
		}
		for devID, dev := range rec.Devices {
			copied.Devices[devID] = dev
			if dev.TokenHash != "" {
				s.tokenIndex[dev.TokenHash] = tokenOwner{
					accountID: accID,
					deviceID:  devID,
				}
			}
		}
		for targetID, list := range rec.Invites {
			if len(list) > 0 {
				cp := make([]AccountInviteRecord, len(list))
				copy(cp, list)
				copied.Invites[targetID] = cp
			}
		}
		s.accounts[accID] = copied
	}
	return nil
}

func (s *AccountStore) saveStateLocked() error {
	if s.stateFilePath == "" {
		return nil
	}
	ps := persistedAccountState{
		Accounts: make(map[string]AccountRecord, len(s.accounts)),
	}
	for accID, rec := range s.accounts {
		devs := make(map[string]AccountDeviceRecord, len(rec.Devices))
		for devID, dev := range rec.Devices {
			devs[devID] = dev
		}
		invs := make(map[string][]AccountInviteRecord, len(rec.Invites))
		for targetID, list := range rec.Invites {
			if len(list) > 0 {
				cp := make([]AccountInviteRecord, len(list))
				copy(cp, list)
				invs[targetID] = cp
			}
		}
		ps.Accounts[accID] = AccountRecord{
			AccountID: accID,
			Devices:   devs,
			Invites:   invs,
		}
	}
	raw, err := json.MarshalIndent(ps, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteFile0600(s.stateFilePath, raw)
}

func (s *AccountStore) emailEnabled() bool {
	return s.sendMail != nil || s.smtpCfg.configured()
}

func (s *AccountStore) computeAccountID(email string) string {
	h := sha256.New()
	h.Write(s.serverKey)
	h.Write([]byte("|"))
	h.Write([]byte(email))
	return hex.EncodeToString(h.Sum(nil))[:32]
}

func (s *AccountStore) computeCodeMAC(email, code string) []byte {
	mac := hmac.New(sha256.New, s.serverKey)
	mac.Write([]byte(email))
	mac.Write([]byte("|"))
	mac.Write([]byte(code))
	return mac.Sum(nil)
}

func normalizeAndValidateEmail(raw string) (string, bool) {
	email := strings.ToLower(strings.TrimSpace(raw))
	if len(email) == 0 || len(email) > 254 {
		return "", false
	}
	if strings.Count(email, "@") != 1 {
		return "", false
	}
	at := strings.IndexByte(email, '@')
	if at <= 0 || at >= len(email)-1 {
		return "", false
	}
	for i := 0; i < len(email); i++ {
		c := email[i]
		if c <= 0x20 || c >= 0x7f || c == '<' || c == '>' {
			return "", false
		}
	}
	return email, true
}

func generateSixDigitCode() (string, error) {
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%06d", n.Int64()), nil
}

func generateAccountToken() (string, string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", "", err
	}
	token := base64.RawURLEncoding.EncodeToString(buf)
	sum := sha256.Sum256([]byte(token))
	return token, hex.EncodeToString(sum[:]), nil
}

func isTrustedProxyIP(ip net.IP, trusted []*net.IPNet) bool {
	if ip == nil {
		return false
	}
	for _, n := range trusted {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

func normalizeRateLimitIPKey(ip net.IP) string {
	if ip == nil {
		return "unknown"
	}
	if ip4 := ip.To4(); ip4 != nil {
		return ip4.String()
	}
	ip16 := ip.To16()
	if ip16 == nil {
		return "unknown"
	}
	mask := net.CIDRMask(64, 128)
	return (&net.IPNet{IP: ip16.Mask(mask), Mask: mask}).String()
}

func extractClientIP(r *http.Request, trustedProxies []*net.IPNet) string {
	rawHost := strings.TrimSpace(r.RemoteAddr)
	if host, _, err := net.SplitHostPort(rawHost); err == nil && host != "" {
		rawHost = host
	}
	remoteIP := net.ParseIP(rawHost)
	if remoteIP == nil {
		if rawHost != "" {
			return rawHost
		}
		return "unknown"
	}

	clientIP := remoteIP
	if len(trustedProxies) > 0 && isTrustedProxyIP(remoteIP, trustedProxies) {
		if flyIP := net.ParseIP(strings.TrimSpace(r.Header.Get("Fly-Client-IP"))); flyIP != nil {
			clientIP = flyIP
		} else {
			var hops []string
			for _, hdr := range r.Header.Values("X-Forwarded-For") {
				for _, part := range strings.Split(hdr, ",") {
					if trimmed := strings.TrimSpace(part); trimmed != "" {
						hops = append(hops, trimmed)
					}
				}
			}
			for i := len(hops) - 1; i >= 0; i-- {
				hopIP := net.ParseIP(hops[i])
				if hopIP == nil {
					// Stop at malformed hop rather than trusting spoofed entries to its left.
					break
				}
				if !isTrustedProxyIP(hopIP, trustedProxies) {
					clientIP = hopIP
					break
				}
			}
		}
	}
	return normalizeRateLimitIPKey(clientIP)
}

func (s *AccountStore) extractClientIP(r *http.Request) string {
	return extractClientIP(r, s.trustedProxies)
}

func (s *AccountStore) PruneExpired() (int, int) {
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pruneExpiredLocked(now)
}

func (s *AccountStore) pruneExpiredLocked(now time.Time) (int, int) {
	removedCodes := 0
	for accID, rec := range s.pendingCodes {
		if now.After(rec.expiresAt) || rec.attempts >= accountCodeMaxAttempts {
			delete(s.pendingCodes, accID)
			removedCodes++
		}
	}

	removedRates := 0
	cutoff := now.Add(-24 * time.Hour)
	for accID, rec := range s.emailRates {
		kept := rec.sentTimes[:0]
		for _, ts := range rec.sentTimes {
			if ts.After(cutoff) {
				kept = append(kept, ts)
			}
		}
		rec.sentTimes = kept
		if len(rec.sentTimes) == 0 && (rec.lastSent.IsZero() || now.Sub(rec.lastSent) >= accountEmailCooldown) {
			delete(s.emailRates, accID)
			removedRates++
		}
	}

	for ip, entry := range s.ipLimiters {
		if now.Sub(entry.lastUsed) >= accountIPIdleTTL {
			delete(s.ipLimiters, ip)
		}
	}
	return removedCodes, removedRates
}

func redactEmailFromError(err error, email string) string {
	if err == nil {
		return ""
	}
	msg := err.Error()
	if email != "" {
		lowerMsg := strings.ToLower(msg)
		lowerEmail := strings.ToLower(email)
		var b strings.Builder
		for {
			idx := strings.Index(lowerMsg, lowerEmail)
			if idx < 0 {
				b.WriteString(msg)
				break
			}
			b.WriteString(msg[:idx])
			b.WriteString("[redacted]")
			msg = msg[idx+len(lowerEmail):]
			lowerMsg = lowerMsg[idx+len(lowerEmail):]
		}
		msg = b.String()
	}
	fields := strings.Fields(msg)
	for i, f := range fields {
		if strings.Contains(f, "@") {
			fields[i] = "[redacted]"
		}
	}
	return strings.Join(fields, " ")
}

func (s *AccountStore) allowIPLocked(ip string, now time.Time) bool {
	entry, exists := s.ipLimiters[ip]
	if !exists {
		if len(s.ipLimiters) >= s.maxIPLimiters {
			// First evict stale entries.
			for k, v := range s.ipLimiters {
				if now.Sub(v.lastUsed) >= accountIPIdleTTL {
					delete(s.ipLimiters, k)
				}
			}
			// If still at cap, evict the single oldest entry.
			if len(s.ipLimiters) >= s.maxIPLimiters {
				var oldestKey string
				var oldestTime time.Time
				first := true
				for k, v := range s.ipLimiters {
					if first || v.lastUsed.Before(oldestTime) {
						oldestKey = k
						oldestTime = v.lastUsed
						first = false
					}
				}
				if !first {
					delete(s.ipLimiters, oldestKey)
				}
			}
		}
		entry = &ipLimiterEntry{
			bucket:   newTokenBucketWithClock(accountIPRatePerSec, accountIPBurst, s.now),
			lastUsed: now,
		}
		s.ipLimiters[ip] = entry
	}
	entry.lastUsed = now
	return entry.bucket.allow()
}

func (s *AccountStore) sendVerificationMail(to, code string) error {
	if s.sendMail != nil {
		return s.sendMail(to, code)
	}
	return sendSMTPVerificationMail(s.smtpCfg, to, code)
}

func sendSMTPVerificationMail(cfg SMTPConfig, to, code string) error {
	port := cfg.Port
	if port == "" {
		port = "587"
	}
	addr := net.JoinHostPort(cfg.Host, port)
	conn, err := net.DialTimeout("tcp", addr, 10*time.Second)
	if err != nil {
		return fmt.Errorf("smtp dial: %w", err)
	}
	if err := conn.SetDeadline(time.Now().Add(30 * time.Second)); err != nil {
		_ = conn.Close()
		return fmt.Errorf("smtp deadline: %w", err)
	}
	client, err := smtp.NewClient(conn, cfg.Host)
	if err != nil {
		_ = conn.Close()
		return fmt.Errorf("smtp client: %w", err)
	}
	defer client.Close()

	if ok, _ := client.Extension("STARTTLS"); !ok {
		return errors.New("smtp server does not support STARTTLS")
	}
	tlsCfg := &tls.Config{
		ServerName: cfg.Host,
		MinVersion: tls.VersionTLS12,
	}
	if err := client.StartTLS(tlsCfg); err != nil {
		return fmt.Errorf("smtp starttls: %w", err)
	}
	if cfg.User != "" || cfg.Pass != "" {
		auth := smtp.PlainAuth("", cfg.User, cfg.Pass, cfg.Host)
		if err := client.Auth(auth); err != nil {
			return fmt.Errorf("smtp auth: %w", err)
		}
	}
	if err := client.Mail(cfg.From); err != nil {
		return fmt.Errorf("smtp mail from: %w", err)
	}
	if err := client.Rcpt(to); err != nil {
		return fmt.Errorf("smtp rcpt to: %w", err)
	}
	wc, err := client.Data()
	if err != nil {
		return fmt.Errorf("smtp data: %w", err)
	}
	msg := fmt.Sprintf(
		"From: %s\r\nTo: %s\r\nSubject: FOTA Verification Code\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\nYour FOTA verification code is: %s\r\nThis code expires in 10 minutes.\r\n",
		cfg.From, to, code,
	)
	if _, err := wc.Write([]byte(msg)); err != nil {
		_ = wc.Close()
		return fmt.Errorf("smtp write: %w", err)
	}
	if err := wc.Close(); err != nil {
		return fmt.Errorf("smtp close data: %w", err)
	}
	return client.Quit()
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeJSONError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"error": code})
}

func writeMethodNotAllowed(w http.ResponseWriter, allow string) {
	w.Header().Set("Allow", allow)
	writeJSONError(w, http.StatusMethodNotAllowed, "method_not_allowed")
}

func decodeJSONBody(w http.ResponseWriter, r *http.Request, dst any) (int, string) {
	ct := strings.TrimSpace(r.Header.Get("Content-Type"))
	if ct == "" {
		return http.StatusUnsupportedMediaType, "unsupported_media_type"
	}
	mediaType, _, err := mime.ParseMediaType(ct)
	if err != nil || mediaType != "application/json" {
		return http.StatusUnsupportedMediaType, "unsupported_media_type"
	}
	r.Body = http.MaxBytesReader(w, r.Body, accountMaxBodyBytes)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return http.StatusRequestEntityTooLarge, "payload_too_large"
		}
		return http.StatusBadRequest, "invalid_json"
	}
	// Reject trailing non-whitespace tokens.
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		return http.StatusBadRequest, "invalid_json"
	}
	return 0, ""
}

func (s *AccountStore) authenticateBearerLocked(r *http.Request, now time.Time) (*AccountRecord, string, bool) {
	authHeader := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(authHeader) < 8 || !strings.EqualFold(authHeader[:7], "Bearer ") {
		return nil, "", false
	}
	rawToken := strings.TrimSpace(authHeader[7:])
	if len(rawToken) < 16 || len(rawToken) > maxTokenLen {
		return nil, "", false
	}
	sum := sha256.Sum256([]byte(rawToken))
	tokenHash := hex.EncodeToString(sum[:])

	owner, ok := s.tokenIndex[tokenHash]
	if !ok {
		return nil, "", false
	}
	acc, accOk := s.accounts[owner.accountID]
	if !accOk {
		delete(s.tokenIndex, tokenHash)
		return nil, "", false
	}
	dev, devOk := acc.Devices[owner.deviceID]
	if !devOk || !constantTimeHexEqual(dev.TokenHash, tokenHash) {
		delete(s.tokenIndex, tokenHash)
		return nil, "", false
	}
	exp, err := time.Parse(time.RFC3339, dev.TokenExpiresAt)
	if err != nil || !now.Before(exp) {
		delete(s.tokenIndex, tokenHash)
		return nil, "", false
	}
	dev.LastSeen = now.UTC().Format(time.RFC3339)
	acc.Devices[owner.deviceID] = dev
	return acc, owner.deviceID, true
}

func (s *AccountStore) pruneInvitesLocked(acc *AccountRecord, deviceID string, now time.Time) bool {
	if acc.Invites == nil {
		return false
	}
	list := acc.Invites[deviceID]
	if len(list) == 0 {
		return false
	}
	kept := list[:0]
	removed := false
	for _, inv := range list {
		storedAt, err := time.Parse(time.RFC3339, inv.StoredAt)
		if err != nil || now.Sub(storedAt) >= accountInviteTTL {
			removed = true
			continue
		}
		kept = append(kept, inv)
	}
	if len(kept) == 0 {
		delete(acc.Invites, deviceID)
	} else {
		acc.Invites[deviceID] = kept
	}
	return removed
}

func (s *AccountStore) registerRoutes(mux *http.ServeMux) {
	mux.HandleFunc("/api/v1/auth/request-code", s.handleRequestCode)
	mux.HandleFunc("/api/v1/auth/verify", s.handleVerify)
	mux.HandleFunc("/api/v1/account/devices", s.handleDevices)
	mux.HandleFunc("/api/v1/account/invites", s.handleInvites)
}

func (s *AccountStore) handleRequestCode(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeMethodNotAllowed(w, http.MethodPost)
		return
	}
	if !s.emailEnabled() {
		writeJSONError(w, http.StatusServiceUnavailable, "email_disabled")
		return
	}

	var req struct {
		Email string `json:"email"`
	}
	if status, code := decodeJSONBody(w, r, &req); status != 0 {
		writeJSONError(w, status, code)
		return
	}

	email, valid := normalizeAndValidateEmail(req.Email)
	if !valid {
		// Anti-enumeration: always return 202.
		writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
		return
	}

	ip := s.extractClientIP(r)
	now := s.now()
	accID := s.computeAccountID(email)

	var codeToSend string
	s.mu.Lock()
	if len(s.pendingCodes) >= accountMaxIPLimiters || len(s.emailRates) >= accountMaxIPLimiters {
		s.pruneExpiredLocked(now)
	}
	if !s.allowIPLocked(ip, now) {
		s.mu.Unlock()
		writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
		return
	}

	rateRec, ok := s.emailRates[accID]
	if !ok {
		rateRec = &emailRateRecord{}
		s.emailRates[accID] = rateRec
	}
	// Prune timestamps older than 24h.
	cutoff := now.Add(-24 * time.Hour)
	kept := rateRec.sentTimes[:0]
	for _, ts := range rateRec.sentTimes {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	rateRec.sentTimes = kept

	if !rateRec.lastSent.IsZero() && now.Sub(rateRec.lastSent) < accountEmailCooldown {
		s.mu.Unlock()
		writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
		return
	}
	if len(rateRec.sentTimes) >= accountEmailDailyCap {
		s.mu.Unlock()
		writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
		return
	}

	code, err := generateSixDigitCode()
	if err != nil {
		s.mu.Unlock()
		writeJSONError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	codeToSend = code
	s.pendingCodes[accID] = &pendingCodeRecord{
		mac:       s.computeCodeMAC(email, code),
		expiresAt: now.Add(accountCodeTTL),
		attempts:  0,
	}
	rateRec.lastSent = now
	rateRec.sentTimes = append(rateRec.sentTimes, now)
	s.mu.Unlock()

	// Send email strictly outside lock.
	if err := s.sendVerificationMail(email, codeToSend); err != nil {
		log.Printf("account verification mail send failed: %s", redactEmailFromError(err, email))
	}
	writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
}

func (s *AccountStore) handleVerify(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeMethodNotAllowed(w, http.MethodPost)
		return
	}

	var req struct {
		Email        string `json:"email"`
		Code         string `json:"code"`
		DeviceID     string `json:"deviceId"`
		DeviceName   string `json:"deviceName"`
		Platform     string `json:"platform"`
		PublicKey    string `json:"publicKey"`
		AgreementKey string `json:"agreementKey"`
	}
	if status, code := decodeJSONBody(w, r, &req); status != 0 {
		writeJSONError(w, status, code)
		return
	}

	email, validEmail := normalizeAndValidateEmail(req.Email)
	code := strings.TrimSpace(req.Code)
	deviceID := strings.TrimSpace(req.DeviceID)
	deviceName := strings.TrimSpace(req.DeviceName)
	platform := strings.TrimSpace(req.Platform)
	publicKey := strings.TrimSpace(req.PublicKey)
	agreementKey := strings.TrimSpace(req.AgreementKey)

	if !validIdentifier(deviceID, 4, maxIDLen) ||
		!utf8.ValidString(deviceName) ||
		utf8.RuneCountInString(deviceName) > maxNameLen ||
		len(deviceName) > maxNameLen*4 ||
		len(platform) > maxPlatformLen ||
		len(publicKey) > accountMaxKeyLen ||
		len(agreementKey) > accountMaxKeyLen {
		writeJSONError(w, http.StatusBadRequest, "invalid_request")
		return
	}
	if deviceName == "" {
		deviceName = deviceID
	}
	if platform == "" {
		platform = "unknown"
	}

	if !validEmail || len(code) != 6 {
		writeJSONError(w, http.StatusUnauthorized, "invalid_code")
		return
	}

	now := s.now()
	accID := s.computeAccountID(email)
	expectedMAC := s.computeCodeMAC(email, code)

	s.mu.Lock()
	pending, exists := s.pendingCodes[accID]
	if !exists || now.After(pending.expiresAt) || pending.attempts >= accountCodeMaxAttempts {
		delete(s.pendingCodes, accID)
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "invalid_code")
		return
	}
	pending.attempts++
	if !hmac.Equal(pending.mac, expectedMAC) {
		if pending.attempts >= accountCodeMaxAttempts {
			delete(s.pendingCodes, accID)
		}
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "invalid_code")
		return
	}

	// Check device limit BEFORE consuming the valid verification code (P2-5).
	acc, accExists := s.accounts[accID]
	if !accExists {
		acc = &AccountRecord{
			AccountID: accID,
			Devices:   make(map[string]AccountDeviceRecord),
			Invites:   make(map[string][]AccountInviteRecord),
		}
	}
	prevDev, devExists := acc.Devices[deviceID]
	if !devExists && len(acc.Devices) >= accountMaxDevices {
		pending.attempts--
		s.mu.Unlock()
		writeJSONError(w, http.StatusConflict, "device_limit_reached")
		return
	}

	// Code matched and device limit passed: consume it so it cannot be reused.
	delete(s.pendingCodes, accID)

	token, tokenHash, err := generateAccountToken()
	if err != nil {
		s.mu.Unlock()
		writeJSONError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	expiresAt := now.Add(accountTokenTTL).UTC().Format(time.RFC3339)
	newDev := AccountDeviceRecord{
		DeviceID:       deviceID,
		DeviceName:     deviceName,
		Platform:       platform,
		PublicKey:      publicKey,
		AgreementKey:   agreementKey,
		LastSeen:       now.UTC().Format(time.RFC3339),
		TokenHash:      tokenHash,
		TokenExpiresAt: expiresAt,
	}

	if !accExists {
		s.accounts[accID] = acc
	}
	acc.Devices[deviceID] = newDev
	if devExists && prevDev.TokenHash != "" {
		delete(s.tokenIndex, prevDev.TokenHash)
	}
	s.tokenIndex[tokenHash] = tokenOwner{accountID: accID, deviceID: deviceID}

	if err := s.saveStateLocked(); err != nil {
		// Roll back in-memory mutations.
		delete(s.tokenIndex, tokenHash)
		if !accExists {
			delete(s.accounts, accID)
		} else if !devExists {
			delete(acc.Devices, deviceID)
		} else {
			acc.Devices[deviceID] = prevDev
			if prevDev.TokenHash != "" {
				s.tokenIndex[prevDev.TokenHash] = tokenOwner{accountID: accID, deviceID: deviceID}
			}
		}
		s.mu.Unlock()
		writeJSONError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	s.mu.Unlock()

	writeJSON(w, http.StatusOK, map[string]string{
		"accountId": accID,
		"token":     token,
		"expiresAt": expiresAt,
	})
}

func (s *AccountStore) handleDevices(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		s.handleListDevices(w, r)
	case http.MethodDelete:
		s.handleDeleteDevice(w, r)
	default:
		writeMethodNotAllowed(w, "GET, DELETE")
	}
}

func (s *AccountStore) handleListDevices(w http.ResponseWriter, r *http.Request) {
	now := s.now()
	s.mu.Lock()
	acc, _, ok := s.authenticateBearerLocked(r, now)
	if !ok {
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	devices := make([]AccountDeviceView, 0, len(acc.Devices))
	for _, dev := range acc.Devices {
		devices = append(devices, AccountDeviceView{
			DeviceID:     dev.DeviceID,
			DeviceName:   dev.DeviceName,
			Platform:     dev.Platform,
			PublicKey:    dev.PublicKey,
			AgreementKey: dev.AgreementKey,
			LastSeen:     dev.LastSeen,
		})
	}
	s.mu.Unlock()

	sort.Slice(devices, func(i, j int) bool {
		return devices[i].DeviceID < devices[j].DeviceID
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"devices": devices,
	})
}

func (s *AccountStore) handleDeleteDevice(w http.ResponseWriter, r *http.Request) {
	targetID := strings.TrimSpace(r.URL.Query().Get("deviceId"))
	if !validIdentifier(targetID, 4, maxIDLen) {
		writeJSONError(w, http.StatusBadRequest, "invalid_request")
		return
	}

	now := s.now()
	s.mu.Lock()
	acc, _, ok := s.authenticateBearerLocked(r, now)
	if !ok {
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	prevDev, exists := acc.Devices[targetID]
	if exists {
		delete(acc.Devices, targetID)
		if prevDev.TokenHash != "" {
			delete(s.tokenIndex, prevDev.TokenHash)
		}
		var prevInvites map[string][]AccountInviteRecord
		if acc.Invites != nil {
			prevInvites = make(map[string][]AccountInviteRecord, len(acc.Invites))
			for k, v := range acc.Invites {
				cp := make([]AccountInviteRecord, len(v))
				copy(cp, v)
				prevInvites[k] = cp
			}
			delete(acc.Invites, targetID)
			for dst, list := range acc.Invites {
				filtered := list[:0]
				for _, inv := range list {
					if inv.FromDeviceID != targetID {
						filtered = append(filtered, inv)
					}
				}
				if len(filtered) == 0 {
					delete(acc.Invites, dst)
				} else {
					acc.Invites[dst] = filtered
				}
			}
		}
		if err := s.saveStateLocked(); err != nil {
			acc.Devices[targetID] = prevDev
			if prevDev.TokenHash != "" {
				s.tokenIndex[prevDev.TokenHash] = tokenOwner{accountID: acc.AccountID, deviceID: targetID}
			}
			if prevInvites != nil {
				acc.Invites = prevInvites
			}
			s.mu.Unlock()
			writeJSONError(w, http.StatusInternalServerError, "internal_error")
			return
		}
	}
	s.mu.Unlock()

	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

func (s *AccountStore) handleInvites(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodPost:
		s.handlePostInvite(w, r)
	case http.MethodGet:
		s.handleGetInvites(w, r)
	case http.MethodDelete:
		s.handleDeleteInvites(w, r)
	default:
		writeMethodNotAllowed(w, "GET, POST, DELETE")
	}
}

func (s *AccountStore) handlePostInvite(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ToDeviceID  string `json:"toDeviceId"`
		Ciphertext  string `json:"ciphertext"`
		Nonce       string `json:"nonce"`
		CreatedAtMs int64  `json:"createdAtMs"`
	}
	if status, code := decodeJSONBody(w, r, &req); status != 0 {
		writeJSONError(w, status, code)
		return
	}

	toDeviceID := strings.TrimSpace(req.ToDeviceID)
	if !validIdentifier(toDeviceID, 4, maxIDLen) ||
		len(req.Ciphertext) == 0 ||
		len(req.Nonce) == 0 || len(req.Nonce) > accountMaxKeyLen ||
		req.CreatedAtMs <= 0 {
		writeJSONError(w, http.StatusBadRequest, "invalid_request")
		return
	}
	if len(req.Ciphertext) > accountMaxCiphertextLen {
		writeJSONError(w, http.StatusRequestEntityTooLarge, "ciphertext_too_large")
		return
	}

	now := s.now()
	s.mu.Lock()
	acc, callerDeviceID, ok := s.authenticateBearerLocked(r, now)
	if !ok {
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}
	if _, targetExists := acc.Devices[toDeviceID]; !targetExists {
		s.mu.Unlock()
		writeJSONError(w, http.StatusNotFound, "device_not_found")
		return
	}

	s.pruneInvitesLocked(acc, toDeviceID, now)
	if acc.Invites == nil {
		acc.Invites = make(map[string][]AccountInviteRecord)
	}
	if len(acc.Invites[toDeviceID]) >= accountMaxInvitesPerDev {
		s.mu.Unlock()
		writeJSONError(w, http.StatusTooManyRequests, "invite_quota_exceeded")
		return
	}

	rec := AccountInviteRecord{
		FromDeviceID: callerDeviceID,
		Ciphertext:   req.Ciphertext,
		Nonce:        req.Nonce,
		CreatedAtMs:  req.CreatedAtMs,
		StoredAt:     now.UTC().Format(time.RFC3339),
	}
	acc.Invites[toDeviceID] = append(acc.Invites[toDeviceID], rec)
	if err := s.saveStateLocked(); err != nil {
		list := acc.Invites[toDeviceID]
		acc.Invites[toDeviceID] = list[:len(list)-1]
		if len(acc.Invites[toDeviceID]) == 0 {
			delete(acc.Invites, toDeviceID)
		}
		s.mu.Unlock()
		writeJSONError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	s.mu.Unlock()

	writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
}

func (s *AccountStore) handleGetInvites(w http.ResponseWriter, r *http.Request) {
	now := s.now()
	s.mu.Lock()
	acc, callerDeviceID, ok := s.authenticateBearerLocked(r, now)
	if !ok {
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	pruned := s.pruneInvitesLocked(acc, callerDeviceID, now)
	rawList := acc.Invites[callerDeviceID]
	invites := make([]AccountInviteView, 0, len(rawList))
	for _, inv := range rawList {
		invites = append(invites, AccountInviteView{
			FromDeviceID: inv.FromDeviceID,
			Ciphertext:   inv.Ciphertext,
			Nonce:        inv.Nonce,
			CreatedAtMs:  inv.CreatedAtMs,
		})
	}
	if pruned {
		if err := s.saveStateLocked(); err != nil {
			s.mu.Unlock()
			writeJSONError(w, http.StatusInternalServerError, "internal_error")
			return
		}
	}
	s.mu.Unlock()

	writeJSON(w, http.StatusOK, map[string]any{
		"invites": invites,
	})
}

func (s *AccountStore) handleDeleteInvites(w http.ResponseWriter, r *http.Request) {
	fromDeviceID := strings.TrimSpace(r.URL.Query().Get("fromDeviceId"))
	if !validIdentifier(fromDeviceID, 4, maxIDLen) {
		writeJSONError(w, http.StatusBadRequest, "invalid_request")
		return
	}

	now := s.now()
	s.mu.Lock()
	acc, callerDeviceID, ok := s.authenticateBearerLocked(r, now)
	if !ok {
		s.mu.Unlock()
		writeJSONError(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	pruned := s.pruneInvitesLocked(acc, callerDeviceID, now)
	rawList := acc.Invites[callerDeviceID]
	removed := false
	var kept []AccountInviteRecord
	if len(rawList) > 0 {
		kept = make([]AccountInviteRecord, 0, len(rawList))
		for _, inv := range rawList {
			if inv.FromDeviceID == fromDeviceID {
				removed = true
				continue
			}
			kept = append(kept, inv)
		}
		if removed {
			if len(kept) == 0 {
				delete(acc.Invites, callerDeviceID)
			} else {
				acc.Invites[callerDeviceID] = kept
			}
		}
	}
	if removed || pruned {
		if err := s.saveStateLocked(); err != nil {
			if removed {
				acc.Invites[callerDeviceID] = rawList
			}
			s.mu.Unlock()
			writeJSONError(w, http.StatusInternalServerError, "internal_error")
			return
		}
	}
	s.mu.Unlock()

	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}
