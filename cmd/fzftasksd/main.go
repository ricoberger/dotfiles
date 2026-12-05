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

const (
	maxSessionBytes    = 32 << 20 // 32 MiB
	tombstoneRetention = 30 * 24 * time.Hour
)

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
	Rev               int64   `json:"rev"`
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
	args := []string{"-bail", "-batch", "-cmd", ".timeout 5000"}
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
	colsOut, err := s.runSQL("PRAGMA table_info(items);", true)
	if err != nil {
		return fmt.Errorf("inspect items schema: %w", err)
	}
	var colRows []struct {
		Name string `json:"name"`
	}
	if err := json.Unmarshal(bytes.TrimSpace(colsOut), &colRows); err != nil {
		return fmt.Errorf("decode table_info: %w", err)
	}
	hasCol := make(map[string]bool, len(colRows))
	for _, c := range colRows {
		hasCol[c.Name] = true
	}
	var stmts []string
	if !hasCol["repo"] {
		stmts = append(stmts, "ALTER TABLE items ADD COLUMN repo TEXT;")
	}
	if !hasCol["external_workspace"] {
		stmts = append(stmts, "ALTER TABLE items ADD COLUMN external_workspace INTEGER;")
	}
	if !hasCol["host"] {
		stmts = append(stmts,
			"ALTER TABLE items ADD COLUMN host TEXT;",
			fmt.Sprintf(
				"UPDATE items SET host = %s WHERE host IS NULL AND (workspace IS NOT NULL OR pid IS NOT NULL OR state != 'todo');",
				sqlRequiredText(s.hubHost),
			),
		)
	}
	if !hasCol["deleted_at"] {
		stmts = append(stmts, "ALTER TABLE items ADD COLUMN deleted_at INTEGER;")
	}
	if !hasCol["rev"] {
		stmts = append(stmts, "ALTER TABLE items ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;")
	}
	if len(stmts) > 0 {
		tx := "BEGIN IMMEDIATE;\n" + strings.Join(stmts, "\n") + "\nCOMMIT;\n"
		if _, err := s.runSQL(tx, false); err != nil {
			return fmt.Errorf("migrate items schema: %w", err)
		}
	}
	return nil
}

func (s *Server) listItems() ([]Item, error) {
	q := `SELECT key, title, details, repo, workspace, state, pid, updated_at, external_workspace, host, deleted_at, COALESCE(rev, 0) AS rev FROM items;`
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

func (s *Server) upsertItems(items []Item, senderHost string) error {
	if len(items) == 0 {
		return nil
	}
	guard := ""
	if senderHost != "" && senderHost != s.hubHost {
		guard = fmt.Sprintf(
			"NOT (items.state = 'running' AND COALESCE(items.host, '') = %s) AND ",
			sqlRequiredText(s.hubHost),
		)
	}
	var b strings.Builder
	b.WriteString("BEGIN IMMEDIATE;\n")
	for _, it := range items {
		fmt.Fprintf(&b,
			"INSERT INTO items (key, title, details, repo, workspace, state, pid, updated_at, external_workspace, host, deleted_at, rev) "+
				"VALUES (%s, %s, %s, %s, %s, %s, %s, %d, %s, %s, %s, %d) "+
				"ON CONFLICT(key) DO UPDATE SET "+
				"title=excluded.title, details=excluded.details, repo=excluded.repo, "+
				"workspace=excluded.workspace, state=excluded.state, pid=excluded.pid, "+
				"updated_at=excluded.updated_at, external_workspace=excluded.external_workspace, "+
				"host=excluded.host, deleted_at=excluded.deleted_at, rev=excluded.rev "+
				"WHERE %s(excluded.rev > items.rev OR (excluded.rev = items.rev AND (excluded.updated_at > items.updated_at OR (excluded.updated_at = items.updated_at AND excluded.deleted_at IS NOT NULL AND items.deleted_at IS NULL))));\n",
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
			it.Rev,
			guard,
		)
	}
	b.WriteString("COMMIT;\n")
	_, err := s.runSQL(b.String(), false)
	return err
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

func (s *Server) pruneTombstones(nowUnix int64) error {
	cutoff := nowUnix - int64(tombstoneRetention/time.Second)
	_, err := s.runSQL(fmt.Sprintf(
		"DELETE FROM items WHERE deleted_at IS NOT NULL AND deleted_at < %d;",
		cutoff,
	), false)
	return err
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

	var valid []Item
	for _, inc := range req.Items {
		if inc.Key == "" || inc.State == "" {
			continue
		}
		valid = append(valid, inc)
	}

	if err := s.upsertItems(valid, req.Host); err != nil {
		http.Error(w, "write db: "+err.Error(), http.StatusInternalServerError)
		return
	}
	if err := s.pruneTombstones(time.Now().Unix()); err != nil {
		http.Error(w, "prune tombstones: "+err.Error(), http.StatusInternalServerError)
		return
	}

	merged, err := s.listItems()
	if err != nil {
		http.Error(w, "read db: "+err.Error(), http.StatusInternalServerError)
		return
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
		log.Fatal("FZFTASKS_SYNC_TOKEN is required")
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
