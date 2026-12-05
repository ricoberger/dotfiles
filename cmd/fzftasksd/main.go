package main

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const maxSessionBytes = 32 << 20 // 32 MiB

var validSID = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)

type Item struct {
	Key               string  `json:"key"`
	Title             string  `json:"title"`
	Details           *string `json:"details"`
	Repo              *string `json:"repo"`
	Workspace         *string `json:"workspace"`
	State             string  `json:"state"`
	PID               *int64  `json:"pid"`
	UpdatedAt         int64   `json:"updated_at"`
	ExternalWorkspace *int64  `json:"external_workspace"`
	Host              *string `json:"host"`
	DeletedAt         *int64  `json:"deleted_at"`
}

type SyncRequest struct {
	Host  string `json:"host"`
	Items []Item `json:"items"`
}

type SyncResponse struct {
	Host  string `json:"host"`
	Items []Item `json:"items"`
}

type Server struct {
	dbPath      string
	sessionsDir string
	hubHost     string
	token       string
	mu          sync.Mutex
}

func NewServer(stateDir, hubHost, token string) (*Server, error) {
	sessionsDir := filepath.Join(stateDir, "sessions")
	if err := os.MkdirAll(sessionsDir, 0o755); err != nil {
		return nil, fmt.Errorf("create state dirs: %w", err)
	}
	s := &Server{
		dbPath:      filepath.Join(stateDir, "fzftasks.db"),
		sessionsDir: sessionsDir,
		hubHost:     hubHost,
		token:       token,
	}
	if err := s.initDB(); err != nil {
		return nil, err
	}
	return s, nil
}

func (s *Server) runSQL(query string, jsonMode bool) ([]byte, error) {
	args := []string{"-batch", "-cmd", ".timeout 5000"}
	if jsonMode {
		args = append(args, "-json")
	}
	args = append(args, s.dbPath)
	cmd := exec.Command("sqlite3", args...)
	cmd.Stdin = strings.NewReader(query)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("sqlite3: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return stdout.Bytes(), nil
}

func (s *Server) initDB() error {
	schema := `
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS items (
  key        TEXT PRIMARY KEY,
  title      TEXT NOT NULL,
  details    TEXT,
  repo       TEXT,
  workspace  TEXT,
  state      TEXT NOT NULL,
  pid        INTEGER,
  updated_at INTEGER NOT NULL
);
`
	if _, err := s.runSQL(schema, false); err != nil {
		return err
	}
	migrations := []string{
		"ALTER TABLE items ADD COLUMN repo TEXT;",
		"ALTER TABLE items ADD COLUMN external_workspace INTEGER;",
		"ALTER TABLE items ADD COLUMN host TEXT;",
		"ALTER TABLE items ADD COLUMN deleted_at INTEGER;",
	}
	for _, m := range migrations {
		_, _ = s.runSQL(m, false)
	}
	return nil
}

func (s *Server) listItems() ([]Item, error) {
	q := `SELECT key, title, details, repo, workspace, state, pid, updated_at, external_workspace, host, deleted_at FROM items;`
	out, err := s.runSQL(q, true)
	if err != nil {
		return nil, err
	}
	trimmed := bytes.TrimSpace(out)
	if len(trimmed) == 0 {
		return []Item{}, nil
	}
	var items []Item
	if err := json.Unmarshal(trimmed, &items); err != nil {
		return nil, fmt.Errorf("decode sqlite json: %w", err)
	}
	return items, nil
}

func sqlText(v *string) string {
	if v == nil {
		return "NULL"
	}
	return "'" + strings.ReplaceAll(*v, "'", "''") + "'"
}

func sqlRequiredText(v string) string {
	return "'" + strings.ReplaceAll(v, "'", "''") + "'"
}

func sqlInt(v *int64) string {
	if v == nil {
		return "NULL"
	}
	return strconv.FormatInt(*v, 10)
}

func (s *Server) upsertItems(items []Item) error {
	if len(items) == 0 {
		return nil
	}
	var b strings.Builder
	b.WriteString("BEGIN IMMEDIATE;\n")
	for _, it := range items {
		fmt.Fprintf(&b,
			"INSERT INTO items (key, title, details, repo, workspace, state, pid, updated_at, external_workspace, host, deleted_at) "+
				"VALUES (%s, %s, %s, %s, %s, %s, %s, %d, %s, %s, %s) "+
				"ON CONFLICT(key) DO UPDATE SET "+
				"title=excluded.title, details=excluded.details, repo=excluded.repo, "+
				"workspace=excluded.workspace, state=excluded.state, pid=excluded.pid, "+
				"updated_at=excluded.updated_at, external_workspace=excluded.external_workspace, "+
				"host=excluded.host, deleted_at=excluded.deleted_at;\n",
			sqlRequiredText(it.Key),
			sqlRequiredText(it.Title),
			sqlText(it.Details),
			sqlText(it.Repo),
			sqlText(it.Workspace),
			sqlRequiredText(it.State),
			sqlInt(it.PID),
			it.UpdatedAt,
			sqlInt(it.ExternalWorkspace),
			sqlText(it.Host),
			sqlInt(it.DeletedAt),
		)
	}
	b.WriteString("COMMIT;\n")
	_, err := s.runSQL(b.String(), false)
	return err
}

// shouldReplace decides whether incoming should replace existing on the Hub.
func shouldReplace(existing, incoming Item, hubHost, senderHost string) bool {
	// Never let a remote spoke overwrite an item actively running on the Hub.
	if existing.State == "running" && existing.Host != nil && *existing.Host == hubHost && senderHost != hubHost {
		return false
	}
	// If existing is actively running on senderHost, senderHost is authoritative.
	if existing.Host != nil && *existing.Host == senderHost && incoming.UpdatedAt >= existing.UpdatedAt {
		return true
	}
	if incoming.UpdatedAt > existing.UpdatedAt {
		return true
	}
	// Break ties in favor of deletion tombstones so deletes propagate cleanly.
	if incoming.UpdatedAt == existing.UpdatedAt && incoming.DeletedAt != nil && existing.DeletedAt == nil {
		return true
	}
	return false
}

func (s *Server) authOK(r *http.Request) bool {
	if s.token == "" {
		return true
	}
	auth := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if !strings.HasPrefix(auth, prefix) {
		return false
	}
	got := auth[len(prefix):]
	return subtle.ConstantTimeCompare([]byte(got), []byte(s.token)) == 1
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/health", s.handleHealth)
	mux.HandleFunc("/v1/sync", s.handleSync)
	mux.HandleFunc("/v1/sessions/", s.handleSession)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !s.authOK(r) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]string{
		"status": "ok",
		"host":   s.hubHost,
	})
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req SyncRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<20)).Decode(&req); err != nil {
		http.Error(w, "invalid json: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	existingList, err := s.listItems()
	if err != nil {
		http.Error(w, "read db: "+err.Error(), http.StatusInternalServerError)
		return
	}
	byKey := make(map[string]Item, len(existingList))
	for _, it := range existingList {
		byKey[it.Key] = it
	}

	var toUpsert []Item
	for _, inc := range req.Items {
		if inc.Key == "" || inc.State == "" {
			continue
		}
		cur, exists := byKey[inc.Key]
		if !exists || shouldReplace(cur, inc, s.hubHost, req.Host) {
			byKey[inc.Key] = inc
			toUpsert = append(toUpsert, inc)
		}
	}

	if err := s.upsertItems(toUpsert); err != nil {
		http.Error(w, "write db: "+err.Error(), http.StatusInternalServerError)
		return
	}

	merged := make([]Item, 0, len(byKey))
	for _, it := range byKey {
		merged = append(merged, it)
	}
	sort.Slice(merged, func(i, j int) bool { return merged[i].Key < merged[j].Key })

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(SyncResponse{
		Host:  s.hubHost,
		Items: merged,
	})
}

func (s *Server) latestSessionFile(sid string) (string, error) {
	pattern := filepath.Join(s.sessionsDir, "*_"+sid+".jsonl")
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return "", err
	}
	if len(matches) == 0 {
		return "", os.ErrNotExist
	}
	sort.Strings(matches)
	// Prefer a non-mirror (native pi) file if present, otherwise the mirror.
	best := matches[len(matches)-1]
	for i := len(matches) - 1; i >= 0; i-- {
		if !strings.HasPrefix(filepath.Base(matches[i]), "mirror_") {
			best = matches[i]
			break
		}
	}
	return best, nil
}

func (s *Server) handleSession(w http.ResponseWriter, r *http.Request) {
	sid := strings.TrimPrefix(r.URL.Path, "/v1/sessions/")
	if !validSID.MatchString(sid) {
		http.Error(w, "invalid session id", http.StatusBadRequest)
		return
	}

	switch r.Method {
	case http.MethodGet:
		path, err := s.latestSessionFile(sid)
		if errors.Is(err, os.ErrNotExist) {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		data, err := os.ReadFile(path)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		sum := sha256.Sum256(data)
		etag := `"` + hex.EncodeToString(sum[:16]) + `"`
		if r.Header.Get("If-None-Match") == etag {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", etag)
		w.Header().Set("Content-Type", "application/x-ndjson")
		_, _ = w.Write(data)

	case http.MethodPut:
		data, err := io.ReadAll(io.LimitReader(r.Body, maxSessionBytes+1))
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if len(data) > maxSessionBytes {
			http.Error(w, "session too large", http.StatusRequestEntityTooLarge)
			return
		}
		dst := filepath.Join(s.sessionsDir, "mirror_"+sid+".jsonl")
		tmp := dst + ".tmp"
		if err := os.WriteFile(tmp, data, 0o600); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if err := os.Rename(tmp, dst); err != nil {
			_ = os.Remove(tmp)
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusNoContent)

	case http.MethodDelete:
		dst := filepath.Join(s.sessionsDir, "mirror_"+sid+".jsonl")
		_ = os.Remove(dst)
		w.WriteHeader(http.StatusNoContent)

	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func defaultHost() string {
	if h := os.Getenv("FZFTASKS_HOST"); h != "" {
		return h
	}
	if out, err := exec.Command("scutil", "--get", "LocalHostName").Output(); err == nil {
		if h := strings.TrimSpace(string(out)); h != "" {
			return h
		}
	}
	if h, err := os.Hostname(); err == nil {
		return strings.Split(h, ".")[0]
	}
	return "unknown"
}

func defaultStateDir() string {
	if d := os.Getenv("FZFTASKS_STATE_DIR"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".local", "state", "fzftasks")
}

func defaultAddr() string {
	if a := os.Getenv("FZFTASKS_SYNC_ADDR"); a != "" {
		return a
	}
	return ":6260"
}

func main() {
	addr := flag.String("addr", defaultAddr(), "listen address")
	stateDir := flag.String("state-dir", defaultStateDir(), "fzftasks state directory")
	host := flag.String("host", defaultHost(), "hub host label")
	token := flag.String("token", os.Getenv("FZFTASKS_SYNC_TOKEN"), "bearer auth token")
	flag.Parse()

	if *token == "" {
		log.Println("warning: FZFTASKS_SYNC_TOKEN is empty; running without authentication")
	}

	srv, err := NewServer(*stateDir, *host, *token)
	if err != nil {
		log.Fatalf("init fzftasksd: %v", err)
	}

	httpServer := &http.Server{
		Addr:              *addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("fzftasksd listening on %s (host=%s, state=%s)", *addr, *host, *stateDir)
	if err := httpServer.ListenAndServe(); err != nil {
		log.Fatalf("listen: %v", err)
	}
}
