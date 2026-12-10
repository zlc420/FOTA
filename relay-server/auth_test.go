package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeClock struct {
	mu  sync.Mutex
	cur time.Time
}

func newFakeClock(start time.Time) *fakeClock {
	return &fakeClock{cur: start.UTC()}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.cur
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.cur = c.cur.Add(d)
}

func doJSONRequest(t *testing.T, method, url, token string, body any) (*http.Response, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal request: %v", err)
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, url, reader)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do request %s %s: %v", method, url, err)
	}
	defer resp.Body.Close()
	respBody, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read response body: %v", err)
	}
	return resp, respBody
}

func TestAccountEmailDisabledAndHTTPHygiene(t *testing.T) {
	cfg := DefaultHubConfig()
	cfg.SMTPHost = ""
	cfg.SMTPFrom = ""
	cfg.sendMail = nil
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	// Unconfigured SMTP returns 503 email_disabled + Cache-Control: no-store.
	resp, body := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503, got %d (%s)", resp.StatusCode, string(body))
	}
	if resp.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store, got %q", resp.Header.Get("Cache-Control"))
	}
	if !strings.Contains(string(body), `"email_disabled"`) {
		t.Fatalf("expected email_disabled error, got %s", string(body))
	}

	// Disallowed methods -> 405 + Cache-Control: no-store.
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/api/v1/auth/request-code"},
		{http.MethodGet, "/api/v1/auth/verify"},
		{http.MethodPost, "/api/v1/account/devices"},
		{http.MethodPut, "/api/v1/account/invites"},
	} {
		r, _ := doJSONRequest(t, tc.method, srv.URL+tc.path, "", nil)
		if r.StatusCode != http.StatusMethodNotAllowed {
			t.Fatalf("%s %s: expected 405, got %d", tc.method, tc.path, r.StatusCode)
		}
		if r.Header.Get("Cache-Control") != "no-store" {
			t.Fatalf("%s %s: expected Cache-Control: no-store, got %q", tc.method, tc.path, r.Header.Get("Cache-Control"))
		}
	}

	// Non-JSON content type -> 415.
	req, _ := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/auth/verify", strings.NewReader(`{"email":"a@b.c"}`))
	req.Header.Set("Content-Type", "text/plain")
	r415, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("do 415 req: %v", err)
	}
	_ = r415.Body.Close()
	if r415.StatusCode != http.StatusUnsupportedMediaType {
		t.Fatalf("expected 415, got %d", r415.StatusCode)
	}
	if r415.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on 415")
	}

	// Oversized JSON body (>16KiB) -> 413, never echoing user input.
	secretInput := "SENSITIVE_USER_INPUT_MARKER"
	bigBody := fmt.Sprintf(`{"email":"%s@example.com","code":"%s"}`, secretInput, strings.Repeat("x", 17*1024))
	reqBig, _ := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/auth/verify", strings.NewReader(bigBody))
	reqBig.Header.Set("Content-Type", "application/json")
	r413, err := http.DefaultClient.Do(reqBig)
	if err != nil {
		t.Fatalf("do 413 req: %v", err)
	}
	b413, _ := io.ReadAll(r413.Body)
	_ = r413.Body.Close()
	if r413.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413, got %d (%s)", r413.StatusCode, string(b413))
	}
	if strings.Contains(string(b413), secretInput) {
		t.Fatalf("error response echoed user input: %s", string(b413))
	}
}

func TestAccountAuthFlowRateLimitsAndSecurity(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC))

	var mailMu sync.Mutex
	var sent []struct{ to, code string }
	var hub *Hub

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.sendMail = func(to, code string) error {
		// Verify sendMail is invoked strictly outside AccountStore.mu.
		if hub != nil {
			if !hub.accounts.mu.TryLock() {
				t.Errorf("sendMail was called while AccountStore.mu was held")
			} else {
				hub.accounts.mu.Unlock()
			}
		}
		mailMu.Lock()
		sent = append(sent, struct{ to, code string }{to: to, code: code})
		mailMu.Unlock()
		return nil
	}

	hub = newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	// Invalid emails still return 202 and do not send mail (anti-enumeration).
	for _, bad := range []string{"", "no-at-sign", "a@@b.com", strings.Repeat("a", 250) + "@b.com", "a\r\n@b.com"} {
		resp, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{"email": bad})
		if resp.StatusCode != http.StatusAccepted {
			t.Fatalf("bad email %q: expected 202, got %d", bad, resp.StatusCode)
		}
	}
	mailMu.Lock()
	if len(sent) != 0 {
		t.Fatalf("expected 0 mails sent for invalid emails, got %d", len(sent))
	}
	mailMu.Unlock()

	// Request code with uppercase + surrounding spaces -> normalized to lowercase.
	resp, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "  Alice@Example.COM  ",
	})
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202, got %d", resp.StatusCode)
	}
	mailMu.Lock()
	if len(sent) != 1 || sent[0].to != "alice@example.com" || len(sent[0].code) != 6 {
		t.Fatalf("unexpected sent mail: %+v", sent)
	}
	code1 := sent[0].code
	mailMu.Unlock()

	// Cooldown 60s: requesting again at +30s returns 202 but does not send.
	clk.Advance(30 * time.Second)
	resp, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 during cooldown, got %d", resp.StatusCode)
	}
	mailMu.Lock()
	if len(sent) != 1 {
		t.Fatalf("expected cooldown to suppress second mail, got %d", len(sent))
	}
	mailMu.Unlock()

	// 5 failed attempts invalidate the code even if the 6th uses the right code.
	wrongCode := "000000"
	if code1 == wrongCode {
		wrongCode = "999999"
	}
	for i := 0; i < 5; i++ {
		r, b := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
			"email":      "alice@example.com",
			"code":       wrongCode,
			"deviceId":   "dev-win-1",
			"deviceName": "WinPC",
			"platform":   "windows",
		})
		if r.StatusCode != http.StatusUnauthorized || !strings.Contains(string(b), `"invalid_code"`) {
			t.Fatalf("attempt %d: expected 401 invalid_code, got %d %s", i+1, r.StatusCode, string(b))
		}
	}
	rExhausted, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "alice@example.com",
		"code":     code1,
		"deviceId": "dev-win-1",
	})
	if rExhausted.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected code to be invalidated after 5 failed attempts, got %d", rExhausted.StatusCode)
	}

	// Advance past cooldown -> request code2 -> let it expire after 10min.
	clk.Advance(31 * time.Second)
	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	mailMu.Lock()
	code2 := sent[len(sent)-1].code
	mailMu.Unlock()

	clk.Advance(10*time.Minute + 1*time.Second)
	rExpired, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "alice@example.com",
		"code":     code2,
		"deviceId": "dev-win-1",
	})
	if rExpired.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected expired code to fail with 401, got %d", rExpired.StatusCode)
	}

	// Request code3 and verify successfully.
	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	mailMu.Lock()
	code3 := sent[len(sent)-1].code
	mailMu.Unlock()

	rOK, bOK := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":        "ALICE@example.com",
		"code":         code3,
		"deviceId":     "dev-win-1",
		"deviceName":   "WinPC",
		"platform":     "windows",
		"publicKey":    "ed25519-pub-1",
		"agreementKey": "x25519-pub-1",
	})
	if rOK.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d (%s)", rOK.StatusCode, string(bOK))
	}
	var verifyResp struct {
		AccountID string `json:"accountId"`
		Token     string `json:"token"`
		ExpiresAt string `json:"expiresAt"`
	}
	if err := json.Unmarshal(bOK, &verifyResp); err != nil {
		t.Fatalf("unmarshal verifyResp: %v", err)
	}
	if len(verifyResp.AccountID) != 32 || len(verifyResp.Token) != 43 {
		t.Fatalf("unexpected accountId/token lengths: %+v", verifyResp)
	}
	expTime, err := time.Parse(time.RFC3339, verifyResp.ExpiresAt)
	if err != nil {
		t.Fatalf("invalid RFC3339 expiresAt: %v", err)
	}
	if expTime.Sub(clk.Now()) != 90*24*time.Hour {
		t.Fatalf("expected 90d expiry, got %v", expTime.Sub(clk.Now()))
	}

	// Single-use code: replaying code3 fails with 401.
	rReplay, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "alice@example.com",
		"code":     code3,
		"deviceId": "dev-win-1",
	})
	if rReplay.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected code replay to return 401, got %d", rReplay.StatusCode)
	}

	// Daily cap: 3 already sent; send 7 more (total 10), 11th must be suppressed.
	for i := 0; i < 7; i++ {
		clk.Advance(61 * time.Second)
		_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
			"email": "alice@example.com",
		})
	}
	mailMu.Lock()
	if len(sent) != 10 {
		t.Fatalf("expected 10 mails sent up to daily cap, got %d", len(sent))
	}
	mailMu.Unlock()

	clk.Advance(61 * time.Second)
	respCap, _ := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	if respCap.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 on daily cap, got %d", respCap.StatusCode)
	}
	mailMu.Lock()
	if len(sent) != 10 {
		t.Fatalf("expected 11th mail within 24h to be suppressed, got %d", len(sent))
	}
	mailMu.Unlock()

	// Advancing 24h resets the daily cap.
	clk.Advance(24 * time.Hour)
	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "alice@example.com",
	})
	mailMu.Lock()
	if len(sent) != 11 {
		t.Fatalf("expected mail to resume after 24h, got %d", len(sent))
	}
	mailMu.Unlock()
}

func TestAccountDevicesInvitesPersistenceAndLimits(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 7, 1, 8, 0, 0, 0, time.UTC))
	dir := t.TempDir()
	stateFile := filepath.Join(dir, "account-state.json")
	keyFile := filepath.Join(dir, "server-key.hex")

	var lastCode string
	var codeMu sync.Mutex
	makeCfg := func() HubConfig {
		cfg := DefaultHubConfig()
		cfg.now = clk.Now
		cfg.AccountStateFile = stateFile
		cfg.ServerKeyFile = keyFile
		cfg.sendMail = func(to, code string) error {
			codeMu.Lock()
			lastCode = code
			codeMu.Unlock()
			return nil
		}
		return cfg
	}

	hub1 := newTestHub(t, makeCfg())
	defer hub1.Close()
	srv1 := httptest.NewServer(newMux(hub1))
	defer srv1.Close()

	loginDevice := func(srvURL, email, devID, name, platform string) (int, string, string) {
		clk.Advance(61 * time.Second)
		_, _ = doJSONRequest(t, http.MethodPost, srvURL+"/api/v1/auth/request-code", "", map[string]string{"email": email})
		codeMu.Lock()
		c := lastCode
		codeMu.Unlock()
		r, b := doJSONRequest(t, http.MethodPost, srvURL+"/api/v1/auth/verify", "", map[string]string{
			"email":        email,
			"code":         c,
			"deviceId":     devID,
			"deviceName":   name,
			"platform":     platform,
			"publicKey":    "pub-" + devID,
			"agreementKey": "agr-" + devID,
		})
		if r.StatusCode != http.StatusOK {
			return r.StatusCode, "", ""
		}
		var out struct {
			AccountID string `json:"accountId"`
			Token     string `json:"token"`
		}
		_ = json.Unmarshal(b, &out)
		return r.StatusCode, out.AccountID, out.Token
	}

	st, accA1, tokA1 := loginDevice(srv1.URL, "bob@example.com", "dev-01", "Laptop", "windows")
	if st != http.StatusOK {
		t.Fatalf("login dev-01 failed: %d", st)
	}
	st, accA2, tokA2 := loginDevice(srv1.URL, "bob@example.com", "dev-02", "Phone", "android")
	if st != http.StatusOK || accA1 != accA2 {
		t.Fatalf("login dev-02 failed: st=%d acc1=%s acc2=%s", st, accA1, accA2)
	}

	// Register another account's device to test cross-account isolation.
	st, accOther, _ := loginDevice(srv1.URL, "carol@example.com", "dev-carol", "CarolPhone", "android")
	if st != http.StatusOK || accOther == accA1 {
		t.Fatalf("carol login failed or collided")
	}

	// Verify persisted files exist with 0600 permissions and contain no plaintext email or token.
	for _, p := range []string{stateFile, keyFile} {
		fi, err := os.Stat(p)
		if err != nil {
			t.Fatalf("stat %s: %v", p, err)
		}
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("%s expected mode 0600, got %o", p, fi.Mode().Perm())
		}
	}
	rawState, err := os.ReadFile(stateFile)
	if err != nil {
		t.Fatalf("read state file: %v", err)
	}
	stateText := string(rawState)
	if strings.Contains(stateText, "bob@example.com") || strings.Contains(stateText, "carol@example.com") {
		t.Fatalf("persisted account state leaked plaintext email")
	}
	if strings.Contains(stateText, tokA1) || strings.Contains(stateText, tokA2) {
		t.Fatalf("persisted account state leaked raw bearer token")
	}

	// List devices.
	rList, bList := doJSONRequest(t, http.MethodGet, srv1.URL+"/api/v1/account/devices", tokA1, nil)
	if rList.StatusCode != http.StatusOK {
		t.Fatalf("GET devices failed: %d %s", rList.StatusCode, string(bList))
	}
	var listResp struct {
		Devices []AccountDeviceView `json:"devices"`
	}
	if err := json.Unmarshal(bList, &listResp); err != nil {
		t.Fatalf("unmarshal devices: %v", err)
	}
	if len(listResp.Devices) != 2 || listResp.Devices[0].DeviceID != "dev-01" || listResp.Devices[1].DeviceID != "dev-02" {
		t.Fatalf("unexpected devices: %+v", listResp.Devices)
	}

	// Invites: cross-account target -> 404.
	rCross, _ := doJSONRequest(t, http.MethodPost, srv1.URL+"/api/v1/account/invites", tokA1, map[string]any{
		"toDeviceId":  "dev-carol",
		"ciphertext":  "abc",
		"nonce":       "n1",
		"createdAtMs": clk.Now().UnixMilli(),
	})
	if rCross.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for cross-account invite, got %d", rCross.StatusCode)
	}

	// Invites: ciphertext > 8KiB -> 413.
	rTooBig, _ := doJSONRequest(t, http.MethodPost, srv1.URL+"/api/v1/account/invites", tokA1, map[string]any{
		"toDeviceId":  "dev-02",
		"ciphertext":  strings.Repeat("A", 8*1024+1),
		"nonce":       "n1",
		"createdAtMs": clk.Now().UnixMilli(),
	})
	if rTooBig.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >8KiB ciphertext, got %d", rTooBig.StatusCode)
	}

	// Invites: up to 8 per device, 9th rejected with 429.
	for i := 0; i < 8; i++ {
		rInv, _ := doJSONRequest(t, http.MethodPost, srv1.URL+"/api/v1/account/invites", tokA1, map[string]any{
			"toDeviceId":  "dev-02",
			"ciphertext":  fmt.Sprintf("ct-%d", i),
			"nonce":       fmt.Sprintf("n-%d", i),
			"createdAtMs": clk.Now().UnixMilli() + int64(i),
		})
		if rInv.StatusCode != http.StatusAccepted {
			t.Fatalf("invite %d: expected 202, got %d", i, rInv.StatusCode)
		}
	}
	r9, _ := doJSONRequest(t, http.MethodPost, srv1.URL+"/api/v1/account/invites", tokA1, map[string]any{
		"toDeviceId":  "dev-02",
		"ciphertext":  "ct-8",
		"nonce":       "n-8",
		"createdAtMs": clk.Now().UnixMilli(),
	})
	if r9.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("expected 429 on 9th invite, got %d", r9.StatusCode)
	}

	// Restart server from persisted state and server key -> invites & tokens survive!
	srv1.Close()
	hub1.Close()

	hub2 := newTestHub(t, makeCfg())
	defer hub2.Close()
	srv2 := httptest.NewServer(newMux(hub2))
	defer srv2.Close()

	// Pull invites as dev-02 -> gets all 8, and retains them until explicitly acknowledged via DELETE.
	rPull, bPull := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/invites", tokA2, nil)
	if rPull.StatusCode != http.StatusOK {
		t.Fatalf("GET invites failed: %d", rPull.StatusCode)
	}
	var invResp struct {
		Invites []AccountInviteView `json:"invites"`
	}
	if err := json.Unmarshal(bPull, &invResp); err != nil {
		t.Fatalf("unmarshal invites: %v", err)
	}
	if len(invResp.Invites) != 8 || invResp.Invites[0].FromDeviceID != "dev-01" || invResp.Invites[0].Ciphertext != "ct-0" {
		t.Fatalf("unexpected invites: %+v", invResp.Invites)
	}
	// Second pull still returns all 8 pending invites (not auto-deleted on GET).
	_, bPull2 := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/invites", tokA2, nil)
	invResp.Invites = nil
	_ = json.Unmarshal(bPull2, &invResp)
	if len(invResp.Invites) != 8 {
		t.Fatalf("expected invites to be retained across repeated GETs, got %d", len(invResp.Invites))
	}

	// DELETE without fromDeviceId -> 400.
	rBadDel, _ := doJSONRequest(t, http.MethodDelete, srv2.URL+"/api/v1/account/invites", tokA2, nil)
	if rBadDel.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on DELETE invites without fromDeviceId, got %d", rBadDel.StatusCode)
	}

	// DELETE with fromDeviceId=dev-01 -> 204 and clears invites for dev-02 from dev-01.
	rAckDel, _ := doJSONRequest(t, http.MethodDelete, srv2.URL+"/api/v1/account/invites?fromDeviceId=dev-01", tokA2, nil)
	if rAckDel.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 on DELETE invites, got %d", rAckDel.StatusCode)
	}
	if rAckDel.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on DELETE invites 204")
	}
	_, bPullAfterDel := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/invites", tokA2, nil)
	invResp.Invites = nil
	_ = json.Unmarshal(bPullAfterDel, &invResp)
	if len(invResp.Invites) != 0 {
		t.Fatalf("expected invites to be cleared after DELETE, got %d", len(invResp.Invites))
	}

	// Invite TTL 30min: send one, advance 30m1s, pull returns 0.
	_, _ = doJSONRequest(t, http.MethodPost, srv2.URL+"/api/v1/account/invites", tokA1, map[string]any{
		"toDeviceId":  "dev-02",
		"ciphertext":  "ephemeral",
		"nonce":       "n-exp",
		"createdAtMs": clk.Now().UnixMilli(),
	})
	clk.Advance(30*time.Minute + time.Second)
	_, bPullExp := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/invites", tokA2, nil)
	_ = json.Unmarshal(bPullExp, &invResp)
	if len(invResp.Invites) != 0 {
		t.Fatalf("expected expired invite to be pruned, got %d", len(invResp.Invites))
	}

	// Delete dev-02 -> 204 and revokes tokA2.
	rDel, _ := doJSONRequest(t, http.MethodDelete, srv2.URL+"/api/v1/account/devices?deviceId=dev-02", tokA1, nil)
	if rDel.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 on DELETE device, got %d", rDel.StatusCode)
	}
	if rDel.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store on 204")
	}
	rRevoked, _ := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/devices", tokA2, nil)
	if rRevoked.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected deleted device token to return 401, got %d", rRevoked.StatusCode)
	}

	// Token 90-day expiry: advance 90d -> tokA1 returns 401.
	clk.Advance(90 * 24 * time.Hour)
	rExpTok, _ := doJSONRequest(t, http.MethodGet, srv2.URL+"/api/v1/account/devices", tokA1, nil)
	if rExpTok.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 90d-expired token to return 401, got %d", rExpTok.StatusCode)
	}
}

func TestAccountDeviceLimit16AndIPLimiterEviction(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC))
	var lastCode string
	var codeMu sync.Mutex

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.sendMail = func(to, code string) error {
		codeMu.Lock()
		lastCode = code
		codeMu.Unlock()
		return nil
	}

	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	// Register 16 devices (advancing past daily cap when needed).
	for i := 1; i <= 16; i++ {
		if i == 11 {
			clk.Advance(25 * time.Hour)
		} else {
			clk.Advance(61 * time.Second)
		}
		_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
			"email": "many@example.com",
		})
		codeMu.Lock()
		c := lastCode
		codeMu.Unlock()
		r, b := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
			"email":    "many@example.com",
			"code":     c,
			"deviceId": fmt.Sprintf("dev-%02d", i),
		})
		if r.StatusCode != http.StatusOK {
			t.Fatalf("device %d: expected 200, got %d (%s)", i, r.StatusCode, string(b))
		}
	}

	// 17th device must be rejected with 409 device_limit_reached.
	clk.Advance(61 * time.Second)
	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "many@example.com",
	})
	codeMu.Lock()
	c17 := lastCode
	codeMu.Unlock()
	r17, b17 := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "many@example.com",
		"code":     c17,
		"deviceId": "dev-17",
	})
	if r17.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 for 17th device, got %d (%s)", r17.StatusCode, string(b17))
	}

	// Test IP limiter map cap and eviction directly.
	hub.accounts.mu.Lock()
	hub.accounts.maxIPLimiters = 3
	hub.accounts.ipLimiters = make(map[string]*ipLimiterEntry)
	t0 := clk.Now()
	hub.accounts.allowIPLocked("10.0.0.1", t0)
	hub.accounts.allowIPLocked("10.0.0.2", t0.Add(1*time.Second))
	hub.accounts.allowIPLocked("10.0.0.3", t0.Add(2*time.Second))
	// Adding 4th IP must evict the oldest (10.0.0.1).
	hub.accounts.allowIPLocked("10.0.0.4", t0.Add(3*time.Second))
	if len(hub.accounts.ipLimiters) != 3 {
		t.Fatalf("expected ipLimiters len 3, got %d", len(hub.accounts.ipLimiters))
	}
	if _, stillHasOldest := hub.accounts.ipLimiters["10.0.0.1"]; stillHasOldest {
		t.Fatalf("expected oldest IP 10.0.0.1 to be evicted")
	}
	hub.accounts.mu.Unlock()
}

func TestExtractClientIPTrustedProxyCIDRsAndIPv6Slash64(t *testing.T) {
	trusted, err := parseTrustedProxyCIDRs([]string{"172.16.0.0/12", "127.0.0.0/8", "::1/128"})
	if err != nil {
		t.Fatalf("parseTrustedProxyCIDRs: %v", err)
	}

	makeReq := func(remoteAddr, xff string) *http.Request {
		r := httptest.NewRequest(http.MethodPost, "/api/v1/auth/request-code", nil)
		r.RemoteAddr = remoteAddr
		if xff != "" {
			r.Header.Set("X-Forwarded-For", xff)
		}
		return r
	}

	// 1. No trusted proxies -> XFF ignored, RemoteAddr used.
	if got := extractClientIP(makeReq("172.18.0.2:44321", "203.0.113.5"), nil); got != "172.18.0.2" {
		t.Fatalf("expected 172.18.0.2 when no trusted proxies, got %q", got)
	}

	// 2. Untrusted RemoteAddr -> XFF ignored even when trusted proxies are configured.
	if got := extractClientIP(makeReq("198.51.100.9:1234", "203.0.113.5"), trusted); got != "198.51.100.9" {
		t.Fatalf("expected untrusted RemoteAddr 198.51.100.9, got %q", got)
	}

	// 3. Trusted proxy -> rightmost untrusted hop from XFF is selected (ignores spoofed left hop).
	if got := extractClientIP(makeReq("172.18.0.2:1234", "1.1.1.1, 203.0.113.5, 172.18.0.9"), trusted); got != "203.0.113.5" {
		t.Fatalf("expected rightmost untrusted hop 203.0.113.5, got %q", got)
	}

	// 4. IPv6 addresses in the same /64 map to the same rate-limit key.
	k1 := extractClientIP(makeReq("172.18.0.2:1234", "2001:db8:abcd:1234::1"), trusted)
	k2 := extractClientIP(makeReq("172.18.0.2:1234", "2001:db8:abcd:1234:ffff::99"), trusted)
	if k1 != "2001:db8:abcd:1234::/64" || k1 != k2 {
		t.Fatalf("expected matching /64 keys, got k1=%q k2=%q", k1, k2)
	}

	// 5. End-to-end rate limiting behind trusted proxy: distinct XFF clients do not share a bucket,
	// while two IPv6 hosts in the same /64 DO share a bucket.
	clk := newFakeClock(time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC))
	var sentCount int
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.TrustedProxyCIDRs = []string{"172.16.0.0/12"}
	cfg.sendMail = func(to, code string) error {
		sentCount++
		return nil
	}
	hub := newTestHub(t, cfg)
	defer hub.Close()
	mux := newMux(hub)

	postFromProxy := func(xff, email string) {
		body := fmt.Sprintf(`{"email":%q}`, email)
		req := httptest.NewRequest(http.MethodPost, "/api/v1/auth/request-code", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.RemoteAddr = "172.18.0.2:5555"
		req.Header.Set("X-Forwarded-For", xff)
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, req)
		if rec.Code != http.StatusAccepted {
			t.Fatalf("expected 202, got %d", rec.Code)
		}
	}

	// Exhaust client A's 10-burst bucket via proxy.
	for i := 0; i < 12; i++ {
		postFromProxy("203.0.113.10", fmt.Sprintf("userA-%d@example.com", i))
	}
	if sentCount != 10 {
		t.Fatalf("expected 10 mails for client A burst, got %d", sentCount)
	}
	// Client B behind the SAME proxy IP must still be allowed!
	postFromProxy("203.0.113.11", "userB@example.com")
	if sentCount != 11 {
		t.Fatalf("expected client B behind same proxy to succeed (sentCount=11), got %d", sentCount)
	}

	// Exhaust an IPv6 /64 bucket across two different host suffixes in the same /64.
	beforeV6 := sentCount
	for i := 0; i < 10; i++ {
		postFromProxy("2001:db8:1:2::1", fmt.Sprintf("v6a-%d@example.com", i))
	}
	// 11th request from a DIFFERENT address in the same /64 must be rate-limited.
	postFromProxy("2001:db8:1:2::9999", "v6b@example.com")
	if sentCount != beforeV6+10 {
		t.Fatalf("expected IPv6 /64 shared rate limit (sentCount=%d), got %d", beforeV6+10, sentCount)
	}
}

func TestAccountPruneExpiredPendingCodesAndEmailRates(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 12, 2, 0, 0, 0, 0, time.UTC))
	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.sendMail = func(to, code string) error { return nil }
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "prune@example.com",
	})

	hub.accounts.mu.Lock()
	if len(hub.accounts.pendingCodes) != 1 || len(hub.accounts.emailRates) != 1 {
		hub.accounts.mu.Unlock()
		t.Fatalf("expected 1 pendingCode and 1 emailRate")
	}
	hub.accounts.mu.Unlock()

	// Advance past 10m code TTL (but < 24h): pendingCodes pruned, emailRates kept.
	clk.Advance(11 * time.Minute)
	rmCodes, rmRates := hub.accounts.PruneExpired()
	if rmCodes != 1 || rmRates != 0 {
		t.Fatalf("expected rmCodes=1 rmRates=0, got %d %d", rmCodes, rmRates)
	}

	// Advance past 24h: emailRates pruned too.
	clk.Advance(24 * time.Hour)
	rmCodes, rmRates = hub.accounts.PruneExpired()
	if rmCodes != 0 || rmRates != 1 {
		t.Fatalf("expected rmCodes=0 rmRates=1, got %d %d", rmCodes, rmRates)
	}
	hub.accounts.mu.Lock()
	if len(hub.accounts.pendingCodes) != 0 || len(hub.accounts.emailRates) != 0 {
		hub.accounts.mu.Unlock()
		t.Fatalf("expected empty maps after prune, got codes=%d rates=%d",
			len(hub.accounts.pendingCodes), len(hub.accounts.emailRates))
	}
	hub.accounts.mu.Unlock()
}

func TestVerifyDeviceLimitDoesNotConsumeValidCode(t *testing.T) {
	clk := newFakeClock(time.Date(2026, 12, 3, 0, 0, 0, 0, time.UTC))
	var mu sync.Mutex
	var lastCode string

	cfg := DefaultHubConfig()
	cfg.now = clk.Now
	cfg.sendMail = func(to, code string) error {
		mu.Lock()
		lastCode = code
		mu.Unlock()
		return nil
	}
	hub := newTestHub(t, cfg)
	defer hub.Close()
	srv := httptest.NewServer(newMux(hub))
	defer srv.Close()

	var firstToken string
	for i := 1; i <= accountMaxDevices; i++ {
		if i > 1 {
			clk.Advance(61 * time.Second)
		}
		if i == 10 {
			clk.Advance(25 * time.Hour)
		}
		_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
			"email": "limit@example.com",
		})
		mu.Lock()
		code := lastCode
		mu.Unlock()
		r, b := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
			"email":    "limit@example.com",
			"code":     code,
			"deviceId": fmt.Sprintf("dev-%02d", i),
		})
		if r.StatusCode != http.StatusOK {
			t.Fatalf("device %d: expected 200, got %d (%s)", i, r.StatusCode, string(b))
		}
		if i == 1 {
			var parsed struct {
				Token string `json:"token"`
			}
			_ = json.Unmarshal(b, &parsed)
			firstToken = parsed.Token
		}
	}

	// Request a code and attempt to verify a 17th device -> 409 device_limit_reached.
	clk.Advance(61 * time.Second)
	_, _ = doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/request-code", "", map[string]string{
		"email": "limit@example.com",
	})
	mu.Lock()
	code17 := lastCode
	mu.Unlock()

	r17, b17 := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "limit@example.com",
		"code":     code17,
		"deviceId": "dev-17",
	})
	if r17.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409, got %d (%s)", r17.StatusCode, string(b17))
	}

	// Delete dev-01, then retry verifying dev-17 with the SAME code17 -> must succeed (200 OK)!
	rDel, _ := doJSONRequest(t, http.MethodDelete, srv.URL+"/api/v1/account/devices?deviceId=dev-01", firstToken, nil)
	if rDel.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 deleting dev-01, got %d", rDel.StatusCode)
	}
	rRetry, bRetry := doJSONRequest(t, http.MethodPost, srv.URL+"/api/v1/auth/verify", "", map[string]string{
		"email":    "limit@example.com",
		"code":     code17,
		"deviceId": "dev-17",
	})
	if rRetry.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 reusing unconsumed code after freeing slot, got %d (%s)", rRetry.StatusCode, string(bRetry))
	}
}

func TestAtomicWriteFile0600AndDefaultServerKeyAndEmailRedaction(t *testing.T) {
	// P2-3: atomicWriteFile0600 creates 0600 file and leaves no temp files behind.
	dir := t.TempDir()
	target := filepath.Join(dir, "state.json")
	if err := atomicWriteFile0600(target, []byte(`{"ok":true}`)); err != nil {
		t.Fatalf("atomicWriteFile0600: %v", err)
	}
	fi, err := os.Stat(target)
	if err != nil {
		t.Fatalf("stat: %v", err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600, got %o", fi.Mode().Perm())
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("readdir: %v", err)
	}
	if len(entries) != 1 || entries[0].Name() != "state.json" {
		t.Fatalf("unexpected leftover files in dir: %v", entries)
	}

	// P2-4: AccountStateFile without ServerKeyFile defaults to server.key in same dir and persists across restarts.
	accDir := t.TempDir()
	accCfg := DefaultHubConfig()
	accCfg.AccountStateFile = filepath.Join(accDir, "account-state.json")
	accCfg.ServerKeyFile = ""
	s1, err := newAccountStore(accCfg)
	if err != nil {
		t.Fatalf("newAccountStore 1: %v", err)
	}
	id1 := s1.computeAccountID("alice@example.com")
	if _, err := os.Stat(filepath.Join(accDir, "server.key")); err != nil {
		t.Fatalf("expected default server.key next to account-state.json: %v", err)
	}
	s2, err := newAccountStore(accCfg)
	if err != nil {
		t.Fatalf("newAccountStore 2: %v", err)
	}
	if id2 := s2.computeAccountID("alice@example.com"); id1 != id2 {
		t.Fatalf("expected stable accountID across restart, got %s vs %s", id1, id2)
	}

	// P2-6: SMTP error redaction strips plaintext email addresses.
	rawErr := errors.New("smtp rcpt to: 550 5.1.1 <Alice.Secret@Example.COM>: User unknown (alias bob@corp.test)")
	redacted := redactEmailFromError(rawErr, "alice.secret@example.com")
	if strings.Contains(strings.ToLower(redacted), "alice.secret") ||
		strings.Contains(strings.ToLower(redacted), "example.com") ||
		strings.Contains(strings.ToLower(redacted), "bob@corp.test") {
		t.Fatalf("redacted error still leaked email: %q", redacted)
	}
}
