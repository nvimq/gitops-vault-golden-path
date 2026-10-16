package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	_ "github.com/lib/pq"
)

// Config holds runtime configuration loaded from environment variables.
type Config struct {
	VaultAddr       string
	VaultRole       string
	VaultCredsPath  string
	VaultToken      string
	K8sTokenPath    string
	DBHost          string
	DBPort          string
	DBName          string
	DBSSLMode       string
	Port            string
	FailReadiness   bool
	MaxRetrySeconds int
}

// VaultLoginResponse represents the response from Vault's Kubernetes login endpoint.
type VaultLoginResponse struct {
	Auth struct {
		ClientToken   string `json:"client_token"`
		LeaseDuration int    `json:"lease_duration"`
		Renewable     bool   `json:"renewable"`
	} `json:"auth"`
}

// VaultDBCredsResponse represents the dynamic DB credential response from Vault.
type VaultDBCredsResponse struct {
	LeaseID       string `json:"lease_id"`
	LeaseDuration int    `json:"lease_duration"`
	Renewable     bool   `json:"renewable"`
	Data          struct {
		Username string `json:"username"`
		Password string `json:"password"`
	} `json:"data"`
}

// Item represents a database row in the items table.
type Item struct {
	ID        int       `json:"id"`
	Name      string    `json:"name"`
	CreatedAt time.Time `json:"created_at"`
}

// AppState manages thread-safe access to dynamic database credentials and the DB pool.
type AppState struct {
	mu           sync.RWMutex
	cfg          Config
	client       *http.Client
	db           *sql.DB
	dbUser       string
	leaseID      string
	leaseTTL     int
	connectedAt  time.Time
	lastErr      error
	isReady      bool
	vaultToken   string
}

// NewAppState initializes an application state with configuration.
func NewAppState(cfg Config) *AppState {
	return &AppState{
		cfg:    cfg,
		client: &http.Client{Timeout: 10 * time.Second},
	}
}

// LoadConfig reads configuration from environment variables with sensible defaults.
func LoadConfig() Config {
	vaultAddr := os.Getenv("VAULT_ADDR")
	if vaultAddr == "" {
		vaultAddr = "http://vault.vault.svc.cluster.local:8200"
	}
	vaultRole := os.Getenv("VAULT_ROLE")
	if vaultRole == "" {
		vaultRole = "sample-app"
	}
	vaultCredsPath := os.Getenv("VAULT_DB_CREDS_PATH")
	if vaultCredsPath == "" {
		vaultCredsPath = "database/creds/app-role"
	}
	k8sTokenPath := os.Getenv("K8S_TOKEN_PATH")
	if k8sTokenPath == "" {
		k8sTokenPath = "/var/run/secrets/kubernetes.io/serviceaccount/token"
	}
	dbHost := os.Getenv("DB_HOST")
	if dbHost == "" {
		dbHost = "postgres.postgres.svc.cluster.local"
	}
	dbPort := os.Getenv("DB_PORT")
	if dbPort == "" {
		dbPort = "5432"
	}
	dbName := os.Getenv("DB_NAME")
	if dbName == "" {
		dbName = "appdb"
	}
	dbSSLMode := os.Getenv("DB_SSLMODE")
	if dbSSLMode == "" {
		dbSSLMode = "disable"
	}
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	failReadiness := strings.EqualFold(os.Getenv("FAIL_READINESS"), "true")

	maxRetrySec := 30
	if val := os.Getenv("MAX_RETRY_SECONDS"); val != "" {
		if n, err := strconv.Atoi(val); err == nil && n > 0 {
			maxRetrySec = n
		}
	}

	return Config{
		VaultAddr:       vaultAddr,
		VaultRole:       vaultRole,
		VaultCredsPath:  vaultCredsPath,
		VaultToken:      os.Getenv("VAULT_TOKEN"),
		K8sTokenPath:    k8sTokenPath,
		DBHost:          dbHost,
		DBPort:          dbPort,
		DBName:          dbName,
		DBSSLMode:       dbSSLMode,
		Port:            port,
		FailReadiness:   failReadiness,
		MaxRetrySeconds: maxRetrySec,
	}
}

// LoginToVault exchanges a Kubernetes ServiceAccount token for a Vault client token.
func (s *AppState) LoginToVault(ctx context.Context) (string, error) {
	// If a static/dev Vault token is explicitly provided (e.g., local tests), use it directly.
	if s.cfg.VaultToken != "" {
		log.Printf("[vault] using pre-configured VAULT_TOKEN")
		return s.cfg.VaultToken, nil
	}

	tokenBytes, err := os.ReadFile(s.cfg.K8sTokenPath)
	if err != nil {
		return "", fmt.Errorf("reading k8s token from %s: %w", s.cfg.K8sTokenPath, err)
	}
	jwt := strings.TrimSpace(string(tokenBytes))

	loginURL := fmt.Sprintf("%s/v1/auth/kubernetes/login", strings.TrimRight(s.cfg.VaultAddr, "/"))
	reqBody, err := json.Marshal(map[string]string{
		"role": s.cfg.VaultRole,
		"jwt":  jwt,
	})
	if err != nil {
		return "", fmt.Errorf("marshaling vault login payload: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, loginURL, bytes.NewReader(reqBody))
	if err != nil {
		return "", fmt.Errorf("creating vault login request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := s.client.Do(req)
	if err != nil {
		return "", fmt.Errorf("vault login request failed: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		return "", fmt.Errorf("vault login returned status %d: %s", resp.StatusCode, string(body))
	}

	var loginResp VaultLoginResponse
	if err := json.NewDecoder(resp.Body).Decode(&loginResp); err != nil {
		return "", fmt.Errorf("decoding vault login response: %w", err)
	}

	if loginResp.Auth.ClientToken == "" {
		return "", errors.New("vault login returned empty client_token")
	}

	log.Printf("[vault] k8s auth successful, client_token obtained (lease: %ds)", loginResp.Auth.LeaseDuration)
	return loginResp.Auth.ClientToken, nil
}

// FetchDBCredentials requests short-lived dynamic PostgreSQL credentials from Vault.
func (s *AppState) FetchDBCredentials(ctx context.Context, token string) (*VaultDBCredsResponse, error) {
	credsURL := fmt.Sprintf("%s/v1/%s", strings.TrimRight(s.cfg.VaultAddr, "/"), strings.TrimLeft(s.cfg.VaultCredsPath, "/"))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, credsURL, nil)
	if err != nil {
		return nil, fmt.Errorf("creating db creds request: %w", err)
	}
	req.Header.Set("X-Vault-Token", token)

	resp, err := s.client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("vault db creds request failed: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(resp.Body)
		return nil, fmt.Errorf("vault db creds returned status %d: %s", resp.StatusCode, string(body))
	}

	var credsResp VaultDBCredsResponse
	if err := json.NewDecoder(resp.Body).Decode(&credsResp); err != nil {
		return nil, fmt.Errorf("decoding db creds response: %w", err)
	}

	if credsResp.Data.Username == "" || credsResp.Data.Password == "" {
		return nil, errors.New("vault returned empty db username or password")
	}

	return &credsResp, nil
}

// RotateCredentials mints new dynamic credentials and updates the active database connection.
func (s *AppState) RotateCredentials(ctx context.Context) (oldUser, newUser string, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	oldUser = s.dbUser

	token, err := s.LoginToVault(ctx)
	if err != nil {
		s.lastErr = err
		return oldUser, "", fmt.Errorf("authenticating to vault: %w", err)
	}
	s.vaultToken = token

	creds, err := s.FetchDBCredentials(ctx, token)
	if err != nil {
		s.lastErr = err
		return oldUser, "", fmt.Errorf("fetching db credentials: %w", err)
	}

	connStr := fmt.Sprintf(
		"postgres://%s:%s@%s:%s/%s?sslmode=%s&connect_timeout=5",
		creds.Data.Username,
		creds.Data.Password,
		s.cfg.DBHost,
		s.cfg.DBPort,
		s.cfg.DBName,
		s.cfg.DBSSLMode,
	)

	newDB, err := sql.Open("postgres", connStr)
	if err != nil {
		s.lastErr = err
		return oldUser, "", fmt.Errorf("opening postgres connection: %w", err)
	}

	// Verify connection
	ctxPing, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := newDB.PingContext(ctxPing); err != nil {
		_ = newDB.Close()
		s.lastErr = err
		return oldUser, "", fmt.Errorf("pinging postgres: %w", err)
	}

	if s.db != nil {
		_ = s.db.Close()
	}

	s.db = newDB
	s.dbUser = creds.Data.Username
	s.leaseID = creds.LeaseID
	s.leaseTTL = creds.LeaseDuration
	s.connectedAt = time.Now()
	s.isReady = true
	s.lastErr = nil

	log.Printf("[db] connected as dynamic user %s (lease: %s, ttl: %ds)", s.dbUser, s.leaseID, s.leaseTTL)
	return oldUser, s.dbUser, nil
}

// BootstrapWithRetry attempts to connect to Vault and Postgres with exponential backoff.
func (s *AppState) BootstrapWithRetry(ctx context.Context) {
	delay := 1 * time.Second
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		s.mu.RLock()
		if s.isReady && s.db != nil {
			s.mu.RUnlock()
			log.Printf("[bootstrap] already connected and ready")
			return
		}
		s.mu.RUnlock()

		log.Printf("[bootstrap] attempting vault login and dynamic db credentials...")
		_, _, err := s.RotateCredentials(ctx)
		if err == nil {
			log.Printf("[bootstrap] dynamic database credentials initialized successfully")
			return
		}
		log.Printf("[bootstrap] attempt failed: %v. Retrying in %v...", err, delay)
		time.Sleep(delay)
		if delay < 5*time.Second {
			delay += 1 * time.Second
		}
	}
}

// HealthzHandler returns 200 OK as a liveness probe.
func (s *AppState) HealthzHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]string{
		"status": "ok",
		"time":   time.Now().UTC().Format(time.RFC3339),
	})
}

// ReadyHandler verifies readiness against database and simulated failure conditions.
func (s *AppState) ReadyHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	if s.cfg.FailReadiness {
		w.WriteHeader(http.StatusServiceUnavailable)
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ready":   false,
			"error":   "readiness probe failure injected via FAIL_READINESS=true",
			"status":  "degraded",
		})
		return
	}

	s.mu.RLock()
	ready := s.isReady && s.db != nil
	lastErr := s.lastErr
	s.mu.RUnlock()

	if !ready {
		if _, _, err := s.RotateCredentials(r.Context()); err == nil {
			ready = true
		}
	}

	if !ready {
		w.WriteHeader(http.StatusServiceUnavailable)
		errMsg := "database not connected"
		if lastErr != nil {
			errMsg = lastErr.Error()
		}
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"ready":  false,
			"error":  errMsg,
			"status": "initializing",
		})
		return
	}

	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"ready":  true,
		"status": "connected",
	})
}

// InfoHandler reports dynamic credential status without ever disclosing the secret password.
func (s *AppState) InfoHandler(w http.ResponseWriter, r *http.Request) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	w.Header().Set("Content-Type", "application/json")

	var itemsCount int
	if s.db != nil {
		_ = s.db.QueryRowContext(r.Context(), "SELECT COUNT(*) FROM items").Scan(&itemsCount)
	}

	resp := map[string]interface{}{
		"status":                 "connected",
		"db_user":                s.dbUser,
		"lease_id":               s.leaseID,
		"lease_duration_seconds": s.leaseTTL,
		"connected_at":           s.connectedAt.UTC().Format(time.RFC3339),
		"db_host":                fmt.Sprintf("%s:%s", s.cfg.DBHost, s.cfg.DBPort),
		"db_name":                s.cfg.DBName,
		"items_count":            itemsCount,
	}

	if s.dbUser == "" || s.db == nil {
		resp["status"] = "disconnected"
		if s.lastErr != nil {
			resp["last_error"] = s.lastErr.Error()
		}
	}

	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(resp)
}

// QueryHandler executes a query against PostgreSQL and proves dynamic role execution.
func (s *AppState) QueryHandler(w http.ResponseWriter, r *http.Request) {
	s.mu.RLock()
	db := s.db
	user := s.dbUser
	s.mu.RUnlock()

	w.Header().Set("Content-Type", "application/json")

	if db == nil {
		w.WriteHeader(http.StatusServiceUnavailable)
		_ = json.NewEncoder(w).Encode(map[string]string{
			"error": "database not connected",
		})
		return
	}

	rows, err := db.QueryContext(r.Context(), "SELECT id, name, created_at FROM items ORDER BY id ASC LIMIT 50")
	if err != nil {
		if _, _, rotateErr := s.RotateCredentials(r.Context()); rotateErr == nil && s.db != nil {
			s.mu.RLock()
			db = s.db
			user = s.dbUser
			s.mu.RUnlock()
			rows, err = db.QueryContext(r.Context(), "SELECT id, name, created_at FROM items ORDER BY id ASC LIMIT 50")
		}
	}
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(map[string]string{
			"error": fmt.Sprintf("executing query: %v", err),
		})
		return
	}
	defer func() { _ = rows.Close() }()

	items := make([]Item, 0)
	for rows.Next() {
		var it Item
		if err := rows.Scan(&it.ID, &it.Name, &it.CreatedAt); err != nil {
			continue
		}
		items = append(items, it)
	}

	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"executed_by": user,
		"total_items": len(items),
		"items":       items,
	})
}

// RefreshHandler mints a new dynamic credential and demonstrates rotation.
func (s *AppState) RefreshHandler(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	if r.Method != http.MethodPost && r.Method != http.MethodGet {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	oldUser, newUser, err := s.RotateCredentials(r.Context())
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(map[string]interface{}{
			"success": false,
			"error":   err.Error(),
		})
		return
	}

	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]interface{}{
		"success":                true,
		"message":                "dynamic credentials rotated successfully from Vault",
		"previous_user":          oldUser,
		"current_user":           newUser,
		"lease_id":               s.leaseID,
		"lease_duration_seconds": s.leaseTTL,
	})
}

func main() {
	cfg := LoadConfig()
	log.Printf("[init] starting sample-app on port %s", cfg.Port)
	log.Printf("[init] vault: %s, role: %s, path: %s", cfg.VaultAddr, cfg.VaultRole, cfg.VaultCredsPath)
	log.Printf("[init] postgres: %s:%s/%s", cfg.DBHost, cfg.DBPort, cfg.DBName)

	state := NewAppState(cfg)

	// Attempt background bootstrap
	go state.BootstrapWithRetry(context.Background())

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", state.HealthzHandler)
	mux.HandleFunc("/ready", state.ReadyHandler)
	mux.HandleFunc("/info", state.InfoHandler)
	mux.HandleFunc("/query", state.QueryHandler)
	mux.HandleFunc("/refresh", state.RefreshHandler)

	srv := &http.Server{
		Addr:         ":" + cfg.Port,
		Handler:      mux,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 10 * time.Second,
	}

	log.Printf("[server] listening on :%s", cfg.Port)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("[server] fatal error: %v", err)
	}
}
