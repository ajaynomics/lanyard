package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/ajaynomics/durable-assistants/passbolt-save/vaultdial"
	"github.com/passbolt/go-passbolt/api"
	"github.com/passbolt/go-passbolt/helper"
)

const productLimit = 8 << 20

var errProduct = errors.New("saved sign-in unavailable")
var productReadPath = regexp.MustCompile(`^/(resources|resource-types|secrets/resource)/[a-f0-9-]{36}\.json$`)

type productCall struct {
	Operation, ID     string
	IncludeVaultUser  bool   `json:"include_vault_user"`
	ExpectedVaultUser string `json:"expected_vault_user"`
}

type productVault struct {
	Origin, Key, Passphrase string
	InternalHosts           string `json:"internal_hosts"`
}

func (v productVault) call(req productCall) (any, error) {
	return v.callOver(req, nil)
}

func (v productVault) callOver(req productCall, wire http.RoundTripper) (any, error) {
	switch req.Operation {
	case "list":
	case "metadata", "read", "screen-read":
		if !uuid.MatchString(req.ID) {
			return nil, errProduct
		}
	default:
		return nil, errProduct
	}
	if req.ExpectedVaultUser != "" && (req.Operation != "screen-read" || !uuid.MatchString(req.ExpectedVaultUser)) {
		return nil, errProduct
	}
	origin, err := url.Parse(v.Origin)
	if err != nil || origin.Hostname() == "" || origin.User != nil || origin.RawQuery != "" || origin.ForceQuery || origin.Fragment != "" || origin.RawPath != "" ||
		origin.Scheme != "https" || v.Key == "" || v.Passphrase == "" {
		return nil, errProduct
	}
	if req.Operation != "screen-read" {
		return productSessions.call(v, origin, req, wire)
	}
	if wire == nil {
		owned := vaultdial.Transport(v.InternalHosts)
		defer owned.CloseIdleConnections()
		wire = owned
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	guard := &productTransport{origin: origin, wire: wire, operation: req.Operation, id: req.ID}
	guard.deadline, _ = ctx.Deadline()
	client, err := api.NewClient(&http.Client{Transport: guard, Timeout: 30 * time.Second}, "SavedSignIns", v.Origin, v.Key, v.Passphrase)
	if err != nil {
		return nil, errProduct
	}
	defer client.ClearCache()
	if client.Login(ctx) != nil {
		return nil, errProduct
	}
	defer func() { _ = client.Logout(ctx) }()
	// Login already fetched the server's account ID. Check it before any
	// resource or secret read in this session, not against the secret later.
	user := client.GetUserID()
	if !uuid.MatchString(user) || (req.ExpectedVaultUser != "" && req.ExpectedVaultUser != user) {
		return nil, errProduct
	}
	return runProduct(ctx, client, req)
}

func runProduct(ctx context.Context, client *api.Client, req productCall) (any, error) {
	metadataUser := ""
	if req.IncludeVaultUser {
		metadataUser = client.GetUserID()
	}
	switch req.Operation {
	case "list":
		return productList(ctx, client, metadataUser)
	case "metadata":
		row, kind, err := productResource(ctx, client, req.ID)
		if err != nil {
			return nil, err
		}
		meta, err := productMetadata(ctx, client, row, kind)
		meta.VaultUserID = metadataUser
		return meta, err
	case "read", "screen-read":
		return productRead(ctx, client, req)
	}
	return nil, errProduct
}

type resourceMetadata struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	URI         string   `json:"uri"`
	URIs        []string `json:"uris"`
	VaultUserID string   `json:"vault_user_id,omitempty"`
}

func productList(ctx context.Context, client *api.Client, vaultUser string) ([]resourceMetadata, error) {
	rows, err := client.GetResources(ctx, nil)
	if err != nil {
		return nil, errProduct
	}
	out := make([]resourceMetadata, 0, len(rows))
	for _, row := range rows {
		if !uuid.MatchString(row.ID) {
			return nil, errProduct
		}
		var kind *api.ResourceType
		if row.Metadata != "" {
			kind, err = productResourceType(ctx, client, row.ResourceTypeID)
			if err != nil {
				return nil, err
			}
		}
		meta, err := productMetadata(ctx, client, &row, kind)
		if err != nil {
			return nil, err
		}
		meta.VaultUserID = vaultUser
		out = append(out, meta)
	}
	return out, nil
}

func productMetadata(ctx context.Context, client *api.Client, row *api.Resource, kind *api.ResourceType) (resourceMetadata, error) {
	fields := map[string]any{"name": row.Name, "uri": row.URI}
	if row.Metadata != "" {
		raw, err := helper.GetResourceMetadata(ctx, client, row, kind)
		fields = nil
		if err != nil || json.Unmarshal([]byte(raw), &fields) != nil {
			return resourceMetadata{}, errProduct
		}
	}
	return productMetadataFields(row, fields), nil
}

func productMetadataFields(row *api.Resource, fields map[string]any) resourceMetadata {
	uris := []string{}
	if row.Metadata == "" {
		if row.URI != "" {
			uris = append(uris, row.URI)
		}
	} else if more, ok := fields["uris"].([]any); ok {
		for _, value := range more {
			if uri, ok := value.(string); ok && uri != "" && !slices.Contains(uris, uri) {
				uris = append(uris, uri)
			}
		}
	}
	return resourceMetadata{ID: row.ID, Name: helper.GetStringField(fields, "name"), URI: productURI(fields), URIs: uris}
}

func productResourceType(ctx context.Context, client *api.Client, id string) (*api.ResourceType, error) {
	if !uuid.MatchString(id) {
		return nil, errProduct
	}
	kind, err := client.GetResourceType(ctx, id)
	if err != nil || kind.ID != id {
		return nil, errProduct
	}
	return kind, nil
}

func productResource(ctx context.Context, client *api.Client, id string) (*api.Resource, *api.ResourceType, error) {
	row, err := client.GetResource(ctx, id)
	if err != nil || row.ID != id || row.Deleted {
		return nil, nil, errProduct
	}
	kind, err := productResourceType(ctx, client, row.ResourceTypeID)
	return row, kind, err
}

func productRead(ctx context.Context, client *api.Client, req productCall) (any, error) {
	var row *api.Resource
	var kind *api.ResourceType
	var err error
	if req.Operation == "read" {
		row, kind, err = productResource(ctx, client, req.ID)
		if err != nil {
			return nil, err
		}
	}
	secret, err := client.GetSecret(ctx, req.ID)
	if err != nil || (secret.ResourceID != "" && secret.ResourceID != req.ID) || (secret.UserID != "" && secret.UserID != client.GetUserID()) {
		return nil, errProduct
	}
	if req.Operation == "screen-read" {
		// Rails checked fresh metadata before calling. Get it again after the
		// secret request so Rails can reject changes during the two reads.
		if secret.ResourceID != req.ID || secret.UserID != client.GetUserID() {
			return nil, errProduct
		}
		row, kind, err = productResource(ctx, client, req.ID)
		if err != nil {
			return nil, err
		}
	}
	_, meta, values, err := helper.GetResourceFieldMaps(client, *row, *secret, *kind, true)
	if err != nil {
		return nil, errProduct
	}
	metadata := productMetadataFields(row, meta)
	description := helper.GetStringField(values, "description")
	if description == "" {
		description = helper.GetStringField(meta, "description")
	}
	return map[string]any{
		"id": metadata.ID, "name": metadata.Name, "uri": metadata.URI, "uris": metadata.URIs, "username": helper.GetStringField(meta, "username"),
		"password": helper.GetStringField(values, "password"), "description": description,
		"metadata": map[string]any{"custom_fields": meta["custom_fields"]},
		"secret":   map[string]any{"custom_fields": values["custom_fields"]},
	}, nil
}

func productURI(fields map[string]any) string {
	if uri := helper.GetStringField(fields, "uri"); uri != "" {
		return uri
	}
	if uris, ok := fields["uris"].([]any); ok && len(uris) > 0 {
		uri, _ := uris[0].(string)
		return uri
	}
	return ""
}

type productTransport struct {
	origin        *url.URL
	wire          http.RoundTripper
	deadline      time.Time
	operation, id string
	expired       bool
}

func (t *productTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	if t.operation == "" || r.URL.Scheme != t.origin.Scheme || r.URL.Host != t.origin.Host || r.URL.User != nil || r.URL.RawPath != "" {
		return nil, errProduct
	}
	prefix := strings.TrimRight(path.Clean("/"+t.origin.Path), "/")
	rel := strings.TrimPrefix(r.URL.Path, prefix+"/")
	if rel == r.URL.Path || !t.allows(r.Method, "/"+rel) {
		return nil, errProduct
	}
	// Metadata requests deliberately never ask resources to contain a secret.
	if strings.HasPrefix(rel, "resources") && (r.URL.RawQuery != "" || r.URL.ForceQuery) {
		return nil, errProduct
	}
	// Some SDK decode helpers use context.TODO. Every exchange still shares
	// the caller's absolute budget, even when decoding metadata needs I/O.
	ctx, cancel := context.WithDeadline(r.Context(), t.deadline)
	defer cancel()
	resp, err := t.wire.RoundTrip(r.WithContext(ctx))
	if err != nil {
		return nil, errProduct
	}
	defer resp.Body.Close()
	challenge := r.Method == "POST" && rel == "auth/login.json" && resp.StatusCode == http.StatusUnauthorized && resp.Header.Get("X-GPGAuth-User-Auth-Token") != ""
	if !challenge && resp.StatusCode == http.StatusUnauthorized && rel != "auth/login.json" {
		t.expired = true
		return nil, errProduct
	}
	if (!challenge && (resp.StatusCode < 200 || resp.StatusCode >= 300)) || resp.ContentLength > productLimit {
		return nil, errProduct
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, productLimit+1))
	if err != nil || len(body) > productLimit {
		return nil, errProduct
	}
	resp.Body = io.NopCloser(bytes.NewReader(body))
	return resp, nil
}

func (t productTransport) allows(method, route string) bool {
	switch method {
	case "GET":
		switch route {
		case "/users/me.json", "/settings.json", "/metadata/types/settings.json", "/metadata/keys/settings.json",
			"/metadata/keys.json", "/metadata/session-keys.json", "/password-expiry/settings.json":
			return true
		case "/resources.json":
			return t.operation == "list"
		}
		if !productReadPath.MatchString(route) {
			return false
		}
		if strings.HasPrefix(route, "/resource-types/") {
			return true
		}
		if route == "/resources/"+t.id+".json" {
			return t.operation == "metadata" || t.operation == "read" || t.operation == "screen-read"
		}
		return (t.operation == "read" || t.operation == "screen-read") && route == "/secrets/resource/"+t.id+".json"
	case "POST":
		return (route == "/auth/login.json" && (t.operation == "login" || t.operation == "screen-read")) ||
			(route == "/auth/logout.json" && t.operation == "screen-read")
	}
	return false
}

// Bounded: installs have unbounded workspace/agent vault users.
var productSessions = &sessionStore{byKey: map[[32]byte]*vaultSession{}, limit: 64}

type sessionStore struct {
	mu    sync.Mutex
	byKey map[[32]byte]*vaultSession
	seq   uint64
	limit int
}

type vaultSession struct {
	mu     sync.Mutex
	client *api.Client
	guard  *productTransport
	owned  *http.Transport
	used   uint64 // store.mu only
}

func (s *sessionStore) call(v productVault, origin *url.URL, req productCall, wire http.RoundTripper) (any, error) {
	raw, err := json.Marshal([4]string{v.Origin, v.Key, v.Passphrase, v.InternalHosts})
	if err != nil {
		return nil, errProduct
	}
	key := sha256.Sum256(raw)
	clear(raw)
	s.mu.Lock()
	sess := s.byKey[key]
	if sess == nil {
		sess = &vaultSession{}
		s.byKey[key] = sess
	}
	s.seq++
	sess.used = s.seq
	s.mu.Unlock()
	val, err, live := sess.call(v, origin, req, wire)
	s.mu.Lock()
	defer s.mu.Unlock()
	if !live && s.byKey[key] == sess && sess.mu.TryLock() {
		if sess.client == nil {
			delete(s.byKey, key)
		}
		sess.mu.Unlock()
	} else if live && s.limit > 0 && len(s.byKey) > s.limit {
		oldest, victim := [32]byte{}, (*vaultSession)(nil)
		for k, c := range s.byKey {
			if k != key && (victim == nil || c.used < victim.used) {
				oldest, victim = k, c
			}
		}
		if victim != nil && victim.mu.TryLock() {
			delete(s.byKey, oldest)
			victim.reset()
			victim.mu.Unlock()
		}
	}
	return val, err
}

func (s *vaultSession) call(v productVault, origin *url.URL, req productCall, wire http.RoundTripper) (any, error, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	dl, _ := ctx.Deadline()
	login := func() bool {
		w := wire
		if w == nil {
			s.owned = vaultdial.Transport(v.InternalHosts)
			w = s.owned
		}
		t := &productTransport{origin: origin, wire: w, operation: "login", deadline: dl}
		c, err := api.NewClient(&http.Client{Transport: t, Timeout: 30 * time.Second}, "SavedSignIns", v.Origin, v.Key, v.Passphrase)
		if err != nil || c.Login(ctx) != nil || !uuid.MatchString(c.GetUserID()) {
			if c != nil {
				c.ClearCache()
			}
			s.reset()
			return false
		}
		t.operation, t.deadline, t.expired = "", time.Time{}, false
		s.client, s.guard = c, t
		return true
	}
	run := func() (any, bool, error) {
		t := s.guard
		t.operation, t.id, t.deadline, t.expired = req.Operation, req.ID, dl, false
		defer func() { t.operation, t.id, t.deadline = "", "", time.Time{} }()
		val, err := runProduct(ctx, s.client, req)
		return val, t.expired, err
	}
	warm := s.client != nil
	if !warm && !login() {
		return nil, errProduct, false
	}
	val, expired, err := run()
	if err == nil || !expired {
		return val, err, true
	}
	s.reset()
	if !warm || !login() {
		return nil, errProduct, false
	}
	if val, expired, err = run(); err != nil && expired {
		s.reset()
	}
	return val, err, s.client != nil
}

func (s *vaultSession) reset() {
	if s.client != nil {
		s.client.ClearCache()
	}
	if s.owned != nil {
		s.owned.CloseIdleConnections()
	}
	s.client, s.guard, s.owned = nil, nil, nil
}
