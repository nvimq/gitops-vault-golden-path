package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHealthzHandler(t *testing.T) {
	cfg := Config{Port: "8080"}
	state := NewAppState(cfg)

	req := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	rr := httptest.NewRecorder()

	state.HealthzHandler(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status %d, got %d", http.StatusOK, rr.Code)
	}

	var body map[string]string
	if err := json.NewDecoder(rr.Body).Decode(&body); err != nil {
		t.Fatalf("decoding healthz response: %v", err)
	}
	if body["status"] != "ok" {
		t.Fatalf("expected status 'ok', got '%s'", body["status"])
	}
}

func TestReadyHandler_NotReady(t *testing.T) {
	cfg := Config{Port: "8080"}
	state := NewAppState(cfg)

	req := httptest.NewRequest(http.MethodGet, "/ready", nil)
	rr := httptest.NewRecorder()

	state.ReadyHandler(rr, req)

	if rr.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected status %d for uninitialized state, got %d", http.StatusServiceUnavailable, rr.Code)
	}
}

func TestReadyHandler_FailReadinessInjected(t *testing.T) {
	cfg := Config{Port: "8080", FailReadiness: true}
	state := NewAppState(cfg)
	state.isReady = true

	req := httptest.NewRequest(http.MethodGet, "/ready", nil)
	rr := httptest.NewRecorder()

	state.ReadyHandler(rr, req)

	if rr.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected status %d when FailReadiness=true, got %d", http.StatusServiceUnavailable, rr.Code)
	}

	var body map[string]interface{}
	if err := json.NewDecoder(rr.Body).Decode(&body); err != nil {
		t.Fatalf("decoding response: %v", err)
	}
	if body["status"] != "degraded" {
		t.Fatalf("expected status degraded, got %v", body["status"])
	}
}

func TestInfoHandler_NeverLeaksPassword(t *testing.T) {
	cfg := Config{
		DBHost: "postgres.local",
		DBPort: "5432",
		DBName: "appdb",
	}
	state := NewAppState(cfg)
	state.dbUser = "v-kubernet-app-ro-xyz123"
	state.leaseID = "database/creds/app-role/xyz123"
	state.leaseTTL = 60

	req := httptest.NewRequest(http.MethodGet, "/info", nil)
	rr := httptest.NewRecorder()

	state.InfoHandler(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected status 200, got %d", rr.Code)
	}

	rawBody := rr.Body.String()
	if strings.Contains(rawBody, "password") || strings.Contains(rawBody, "secret") {
		t.Fatalf("CRITICAL SECURITY VIOLATION: password or secret leaked in /info response: %s", rawBody)
	}

	var body map[string]interface{}
	if err := json.Unmarshal([]byte(rawBody), &body); err != nil {
		t.Fatalf("decoding json: %v", err)
	}

	if body["db_user"] != "v-kubernet-app-ro-xyz123" {
		t.Errorf("expected db_user 'v-kubernet-app-ro-xyz123', got %v", body["db_user"])
	}
	if body["lease_id"] != "database/creds/app-role/xyz123" {
		t.Errorf("expected lease_id 'database/creds/app-role/xyz123', got %v", body["lease_id"])
	}
}

func TestVaultLoginAndFetchCreds_MockServer(t *testing.T) {
	// Setup mock Vault HTTP server
	mockVault := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v1/auth/kubernetes/login":
			var req map[string]string
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			if req["role"] != "test-role" || req["jwt"] != "test-token" {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"auth":{"client_token":"mock-vault-token-123","lease_duration":3600,"renewable":true}}`))

		case "/v1/database/creds/app-role":
			if r.Header.Get("X-Vault-Token") != "mock-vault-token-123" {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{
				"lease_id":"database/creds/app-role/mock-lease-1",
				"lease_duration":60,
				"renewable":true,
				"data":{
					"username":"v-kubernet-app-ro-mockuser",
					"password":"mock-db-password"
				}
			}`))

		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer mockVault.Close()

	tmpDir := t.TempDir()
	tokenFile := filepath.Join(tmpDir, "token")
	if err := os.WriteFile(tokenFile, []byte("test-token"), 0600); err != nil {
		t.Fatalf("writing fake token: %v", err)
	}

	cfg := Config{
		VaultAddr:      mockVault.URL,
		VaultRole:      "test-role",
		VaultCredsPath: "database/creds/app-role",
		K8sTokenPath:   tokenFile,
	}

	state := NewAppState(cfg)
	ctx := context.Background()

	token, err := state.LoginToVault(ctx)
	if err != nil {
		t.Fatalf("vault login failed: %v", err)
	}
	if token != "mock-vault-token-123" {
		t.Errorf("expected client_token 'mock-vault-token-123', got '%s'", token)
	}

	creds, err := state.FetchDBCredentials(ctx, token)
	if err != nil {
		t.Fatalf("fetching db credentials failed: %v", err)
	}

	if creds.Data.Username != "v-kubernet-app-ro-mockuser" {
		t.Errorf("expected username 'v-kubernet-app-ro-mockuser', got '%s'", creds.Data.Username)
	}
	if creds.LeaseDuration != 60 {
		t.Errorf("expected lease duration 60, got %d", creds.LeaseDuration)
	}
}

func TestVaultLogin_InvalidCredentials(t *testing.T) {
	mockVault := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"errors":["permission denied"]}`))
	}))
	defer mockVault.Close()

	tmpDir := t.TempDir()
	tokenFile := filepath.Join(tmpDir, "token")
	_ = os.WriteFile(tokenFile, []byte("bad-token"), 0600)

	cfg := Config{
		VaultAddr:      mockVault.URL,
		VaultRole:      "test-role",
		VaultCredsPath: "database/creds/app-role",
		K8sTokenPath:   tokenFile,
	}

	state := NewAppState(cfg)
	_, err := state.LoginToVault(context.Background())
	if err == nil {
		t.Fatalf("expected error on 403 Forbidden, got nil")
	}
}
