package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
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
	delReq := SyncRequest{
		Host: "ricos-mbp",
		Items: []Item{
			{
				Key:       "adhoc:1-test",
				Title:     "Spoke task",
				State:     "done",
				UpdatedAt: 150,
				Host:      strPtr("ricos-mbp"),
				DeletedAt: intPtr(150),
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
