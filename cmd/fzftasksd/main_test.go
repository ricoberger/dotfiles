package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func strPtr(s string) *string { return &s }
func intPtr(i int64) *int64   { return &i }

func TestSyncMergeAndAuth(t *testing.T) {
	dir := t.TempDir()
	srv, err := NewServer(dir, "ricos-mac-mini", "secret-token")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// Unauthenticated request is rejected.
	resp, err := http.Get(ts.URL + "/v1/health")
	if err != nil {
		t.Fatalf("health: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", resp.StatusCode)
	}

	// Authenticated health succeeds.
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/health", nil)
	req.Header.Set("Authorization", "Bearer secret-token")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("auth health: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}

	// Seed Hub with an actively running item on Hub.
	hubItem := Item{
		Key:       "pr:org/repo#1",
		Title:     "Hub running task",
		State:     "running",
		PID:       intPtr(999),
		UpdatedAt: 100,
		Host:      strPtr("ricos-mac-mini"),
	}
	if err := srv.upsertItems([]Item{hubItem}, "ricos-mac-mini"); err != nil {
		t.Fatalf("seed upsert: %v", err)
	}

	// Spoke sends:
	// 1. A newer-looking overwrite of the Hub's running item (must be ignored).
	// 2. A brand-new item created on the spoke (must be inserted).
	syncReq := SyncRequest{
		Host: "ricos-mbp",
		Items: []Item{
			{
				Key:       "pr:org/repo#1",
				Title:     "Stale overwrite attempt",
				State:     "waiting",
				UpdatedAt: 200,
				Host:      strPtr("ricos-mac-mini"),
			},
			{
				Key:       "adhoc:1-test",
				Title:     "Spoke task",
				State:     "todo",
				UpdatedAt: 150,
				Host:      strPtr("ricos-mbp"),
			},
		},
	}
	body, _ := json.Marshal(syncReq)
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/v1/sync", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer secret-token")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("sync: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("sync status: %d", resp.StatusCode)
	}
	var syncResp SyncResponse
	if err := json.NewDecoder(resp.Body).Decode(&syncResp); err != nil {
		t.Fatalf("decode sync response: %v", err)
	}
	if len(syncResp.Items) != 2 {
		t.Fatalf("expected 2 items, got %d", len(syncResp.Items))
	}
	byKey := map[string]Item{}
	for _, it := range syncResp.Items {
		byKey[it.Key] = it
	}
	if byKey["pr:org/repo#1"].State != "running" {
		t.Fatalf("hub running item was overwritten: %+v", byKey["pr:org/repo#1"])
	}
	if byKey["adhoc:1-test"].Title != "Spoke task" {
		t.Fatalf("spoke item missing: %+v", byKey["adhoc:1-test"])
	}

	// Deletion tombstone with equal or newer updated_at propagates.
	recentTS := time.Now().Unix()
	delReq := SyncRequest{
		Host: "ricos-mbp",
		Items: []Item{
			{
				Key:       "adhoc:1-test",
				Title:     "Spoke task",
				State:     "done",
				UpdatedAt: recentTS,
				Host:      strPtr("ricos-mbp"),
				DeletedAt: intPtr(recentTS),
			},
		},
	}
	body, _ = json.Marshal(delReq)
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/v1/sync", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer secret-token")
	resp2, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("delete sync: %v", err)
	}
	defer resp2.Body.Close()
	var delResp SyncResponse
	_ = json.NewDecoder(resp2.Body).Decode(&delResp)
	for _, it := range delResp.Items {
		if it.Key == "adhoc:1-test" && it.DeletedAt == nil {
			t.Fatalf("expected deleted_at tombstone to be stored")
		}
	}
}

func TestSessionUploadDownloadAndETag(t *testing.T) {
	dir := t.TempDir()
	srv, err := NewServer(dir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// Invalid sid rejected.
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/sessions/..%2Fetc", nil)
	req.Header.Set("Authorization", "Bearer tok")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("bad sid: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d", resp.StatusCode)
	}

	// Upload session mirror.
	payload := []byte("{\"type\":\"message\"}\n")
	req, _ = http.NewRequest(http.MethodPut, ts.URL+"/v1/sessions/pr.org.repo.42", bytes.NewReader(payload))
	req.Header.Set("Authorization", "Bearer tok")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("put session: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204, got %d", resp.StatusCode)
	}
	if _, err := os.Stat(filepath.Join(dir, "sessions", "mirror_pr.org.repo.42.jsonl")); err != nil {
		t.Fatalf("mirror file not written: %v", err)
	}

	// Download returns payload and ETag; conditional GET returns 304.
	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/v1/sessions/pr.org.repo.42", nil)
	req.Header.Set("Authorization", "Bearer tok")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("get session: %v", err)
	}
	etag := resp.Header.Get("ETag")
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || etag == "" {
		t.Fatalf("expected 200 with ETag, got %d (%q)", resp.StatusCode, etag)
	}

	req, _ = http.NewRequest(http.MethodGet, ts.URL+"/v1/sessions/pr.org.repo.42", nil)
	req.Header.Set("Authorization", "Bearer tok")
	req.Header.Set("If-None-Match", etag)
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("conditional get: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotModified {
		t.Fatalf("expected 304, got %d", resp.StatusCode)
	}
}

func TestSyncSameSecondTransitions(t *testing.T) {
	dir := t.TempDir()
	srv, err := NewServer(dir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	sendSync := func(host string, items []Item) map[string]Item {
		t.Helper()
		body, _ := json.Marshal(SyncRequest{Host: host, Items: items})
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sync", bytes.NewReader(body))
		req.Header.Set("Authorization", "Bearer tok")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("sync: %v", err)
		}
		defer resp.Body.Close()
		var out SyncResponse
		if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
			t.Fatalf("decode: %v", err)
		}
		m := map[string]Item{}
		for _, it := range out.Items {
			m[it.Key] = it
		}
		return m
	}

	// Same-second transitions: todo (rev 1) -> running (rev 2) -> waiting (rev 3)
	// all with updated_at = 500.
	m := sendSync("ricos-mbp", []Item{{
		Key: "adhoc:fast", Title: "Fast", State: "todo", UpdatedAt: 500, Host: strPtr("ricos-mbp"), Rev: 1,
	}})
	if m["adhoc:fast"].State != "todo" || m["adhoc:fast"].Rev != 1 {
		t.Fatalf("expected todo rev 1, got %+v", m["adhoc:fast"])
	}
	m = sendSync("ricos-mbp", []Item{{
		Key: "adhoc:fast", Title: "Fast", State: "running", PID: intPtr(42), UpdatedAt: 500, Host: strPtr("ricos-mbp"), Rev: 2,
	}})
	if m["adhoc:fast"].State != "running" || m["adhoc:fast"].Rev != 2 {
		t.Fatalf("expected running rev 2, got %+v", m["adhoc:fast"])
	}
	m = sendSync("ricos-mbp", []Item{{
		Key: "adhoc:fast", Title: "Fast", State: "waiting", UpdatedAt: 500, Host: strPtr("ricos-mbp"), Rev: 3,
	}})
	if m["adhoc:fast"].State != "waiting" || m["adhoc:fast"].Rev != 3 {
		t.Fatalf("expected waiting rev 3, got %+v", m["adhoc:fast"])
	}
}

func TestLegacyHostBackfillOneTime(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "fzftasks.db")
	// Seed a legacy DB without the host/deleted_at/rev columns.
	seed := `
CREATE TABLE items (
  key TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  details TEXT,
  repo TEXT,
  workspace TEXT,
  state TEXT NOT NULL,
  pid INTEGER,
  updated_at INTEGER NOT NULL
);
INSERT INTO items (key, title, workspace, state, pid, updated_at) VALUES
  ('adhoc:started', 'Started', '/tmp/ws', 'waiting', NULL, 100),
  ('adhoc:todo', 'Unstarted', NULL, 'todo', NULL, 100);
`
	cmd := exec.Command("sqlite3", dbPath)
	cmd.Stdin = strings.NewReader(seed)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("seed legacy db: %v: %s", err, out)
	}

	srv, err := NewServer(dir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	items, err := srv.listItems()
	if err != nil {
		t.Fatalf("listItems: %v", err)
	}
	byKey := map[string]Item{}
	for _, it := range items {
		byKey[it.Key] = it
	}
	if byKey["adhoc:started"].Host == nil || *byKey["adhoc:started"].Host != "ricos-mac-mini" {
		t.Fatalf("expected started legacy task to be backfilled to hub, got %+v", byKey["adhoc:started"])
	}
	if byKey["adhoc:todo"].Host != nil {
		t.Fatalf("expected unstarted todo task to stay unassigned, got %+v", byKey["adhoc:todo"])
	}
}

func TestSyncConcurrentSameSecondConvergence(t *testing.T) {
	hubDir := t.TempDir()
	spokeDir := t.TempDir()

	srv, err := NewServer(hubDir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	// Both Hub and Spoke independently edit the same key at rev=2, updated_at=600
	// with different states (neither is a deletion).
	if err := srv.upsertItems([]Item{{
		Key: "adhoc:tie", Title: "Hub version", State: "waiting", UpdatedAt: 600, Host: strPtr("ricos-mac-mini"), Rev: 2,
	}}, "ricos-mac-mini"); err != nil {
		t.Fatalf("seed hub: %v", err)
	}

	fzftasksPath := filepath.Join("..", "..", ".local", "bin", "fzftasks")
	runSpoke := func(args ...string) {
		t.Helper()
		cmd := exec.Command(fzftasksPath, args...)
		cmd.Env = append(os.Environ(),
			"FZFTASKS_STATE_DIR="+spokeDir,
			"FZFTASKS_HOST=ricos-mbp",
			"FZFTASKS_SYNC_URL="+ts.URL,
			"FZFTASKS_SYNC_TOKEN=tok",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("fzftasks %v: %v: %s", args, err, out)
		}
	}

	// Initialize spoke DB, then seed a conflicting edit at the same (rev=2, updated_at=600).
	runSpoke("__sync")
	seedSpoke := `UPDATE items SET title = 'Spoke version', state = 'done', updated_at = 600, rev = 2 WHERE key = 'adhoc:tie';`
	cmd := exec.Command("sqlite3", filepath.Join(spokeDir, "fzftasks.db"), seedSpoke)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("seed spoke: %v: %s", err, out)
	}

	// Sync spoke against Hub: Hub wins the tie, and spoke converges to Hub's row.
	runSpoke("__sync")

	hubItems, err := srv.listItems()
	if err != nil {
		t.Fatalf("hub listItems: %v", err)
	}
	spokeSrv, err := NewServer(spokeDir, "ricos-mbp", "tok")
	if err != nil {
		t.Fatalf("spoke NewServer: %v", err)
	}
	spokeItems, err := spokeSrv.listItems()
	if err != nil {
		t.Fatalf("spoke listItems: %v", err)
	}
	if len(hubItems) != 1 || len(spokeItems) != 1 {
		t.Fatalf("expected 1 item on each host, got hub=%d spoke=%d", len(hubItems), len(spokeItems))
	}
	if hubItems[0].State != spokeItems[0].State || hubItems[0].Title != spokeItems[0].Title {
		t.Fatalf("hosts diverged after tie sync: hub=%+v spoke=%+v", hubItems[0], spokeItems[0])
	}
}

func TestTombstoneCleanupDoesNotRepeat(t *testing.T) {
	hubDir := t.TempDir()
	spokeDir := t.TempDir()

	srv, err := NewServer(hubDir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	ws := filepath.Join(spokeDir, "workspaces", "adhoc.del")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatalf("mkdir ws: %v", err)
	}
	recentDel := time.Now().Unix()
	// Hub has a tombstoned spoke item that still carries the old workspace path.
	if err := srv.upsertItems([]Item{{
		Key: "adhoc:del", Title: "Deleted", Workspace: strPtr(ws), State: "done",
		UpdatedAt: recentDel, Host: strPtr("ricos-mbp"), DeletedAt: intPtr(recentDel), Rev: 2,
	}}, "ricos-mac-mini"); err != nil {
		t.Fatalf("seed hub: %v", err)
	}

	fzftasksPath := filepath.Join("..", "..", ".local", "bin", "fzftasks")
	runSpoke := func() {
		t.Helper()
		cmd := exec.Command(fzftasksPath, "__sync")
		cmd.Env = append(os.Environ(),
			"FZFTASKS_STATE_DIR="+spokeDir,
			"FZFTASKS_HOST=ricos-mbp",
			"FZFTASKS_SYNC_URL="+ts.URL,
			"FZFTASKS_SYNC_TOKEN=tok",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("fzftasks __sync: %v: %s", err, out)
		}
	}

	// First sync pulls tombstone, removes ws, and records local cleanup without bumping rev.
	runSpoke()
	if _, err := os.Stat(ws); !os.IsNotExist(err) {
		t.Fatalf("expected workspace to be removed on first sync")
	}

	// Recreate ws as a sentinel: a second sync for the same tombstone must NOT re-run cleanup.
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatalf("recreate sentinel ws: %v", err)
	}
	runSpoke()
	if _, err := os.Stat(ws); err != nil {
		t.Fatalf("cleanup re-ran on unchanged tombstone: %v", err)
	}

	// If the hub recreates the task at rev 3 (with an older timestamp than now),
	// syncing must preserve the recreated live task instead of overwriting it.
	if err := srv.upsertItems([]Item{{
		Key: "adhoc:del", Title: "Recreated", State: "todo",
		UpdatedAt: 701, Host: strPtr("ricos-mac-mini"), DeletedAt: nil, Rev: 3,
	}}, "ricos-mac-mini"); err != nil {
		t.Fatalf("recreate on hub: %v", err)
	}
	runSpoke()

	hubItems, err := srv.listItems()
	if err != nil {
		t.Fatalf("hub listItems: %v", err)
	}
	if len(hubItems) != 1 || hubItems[0].DeletedAt != nil || hubItems[0].Title != "Recreated" {
		t.Fatalf("recreated task on hub was overwritten: %+v", hubItems)
	}
	spokeSrv, err := NewServer(spokeDir, "ricos-mbp", "tok")
	if err != nil {
		t.Fatalf("spoke NewServer: %v", err)
	}
	spokeItems, err := spokeSrv.listItems()
	if err != nil {
		t.Fatalf("spoke listItems: %v", err)
	}
	if len(spokeItems) != 1 || spokeItems[0].DeletedAt != nil || spokeItems[0].Title != "Recreated" {
		t.Fatalf("spoke did not receive recreated task: %+v", spokeItems)
	}
}

func TestLegacyMigrationRollbackOnFailure(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "fzftasks.db")
	// Legacy DB with a trigger that aborts any UPDATE during backfill.
	seed := `
CREATE TABLE items (
  key TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  details TEXT,
  repo TEXT,
  workspace TEXT,
  state TEXT NOT NULL,
  pid INTEGER,
  updated_at INTEGER NOT NULL
);
INSERT INTO items (key, title, workspace, state, pid, updated_at) VALUES
  ('adhoc:started', 'Started', '/tmp/ws', 'waiting', NULL, 100);
CREATE TRIGGER fail_update BEFORE UPDATE ON items BEGIN
  SELECT RAISE(ABORT, 'simulated backfill failure');
END;
`
	cmd := exec.Command("sqlite3", dbPath)
	cmd.Stdin = strings.NewReader(seed)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("seed db: %v: %s", err, out)
	}

	if _, err := NewServer(dir, "ricos-mac-mini", "tok"); err == nil {
		t.Fatalf("expected NewServer to fail when backfill aborts")
	}

	// Verify the transaction rolled back and the host column was NOT added.
	out, err := exec.Command("sqlite3", dbPath, "SELECT name FROM pragma_table_info('items');").CombinedOutput()
	if err != nil {
		t.Fatalf("pragma_table_info: %v: %s", err, out)
	}
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if line == "host" {
			t.Fatalf("host column should have been rolled back on migration failure")
		}
	}
}

func TestPruneOldTombstones(t *testing.T) {
	dir := t.TempDir()
	srv, err := NewServer(dir, "ricos-mac-mini", "tok")
	if err != nil {
		t.Fatalf("NewServer: %v", err)
	}
	now := time.Now().Unix()
	old := now - 31*86400
	recent := now - 5*86400

	if err := srv.upsertItems([]Item{
		{Key: "adhoc:old-del", Title: "Old", State: "done", UpdatedAt: old, DeletedAt: intPtr(old), Rev: 2},
		{Key: "adhoc:recent-del", Title: "Recent", State: "done", UpdatedAt: recent, DeletedAt: intPtr(recent), Rev: 2},
		{Key: "adhoc:live", Title: "Live", State: "waiting", UpdatedAt: old, Rev: 1},
	}, "ricos-mac-mini"); err != nil {
		t.Fatalf("seed: %v", err)
	}
	if err := srv.pruneTombstones(now); err != nil {
		t.Fatalf("pruneTombstones: %v", err)
	}

	items, err := srv.listItems()
	if err != nil {
		t.Fatalf("listItems: %v", err)
	}
	byKey := map[string]Item{}
	for _, it := range items {
		byKey[it.Key] = it
	}
	if _, exists := byKey["adhoc:old-del"]; exists {
		t.Fatalf("expected 31-day-old tombstone to be pruned")
	}
	if _, exists := byKey["adhoc:recent-del"]; !exists {
		t.Fatalf("expected 5-day-old tombstone to be kept")
	}
	if _, exists := byKey["adhoc:live"]; !exists {
		t.Fatalf("expected live item to be kept")
	}
}
