package main

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/pem"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/ProtonMail/gopenpgp/v3/crypto"
	"github.com/ajaynomics/durable-assistants/passbolt-save/vaultdial/vaulttest"
	"github.com/passbolt/go-passbolt/api"
)

func TestWithAccount(t *testing.T) {
	cases := []struct{ description, account, want string }{
		{"", "12345", "Account: 12345"},
		{"Branch: Main Street", "12345", "Account: 12345\nBranch: Main Street"},
		{"Branch: Main Street\nACCOUNT:   old  \nAccount: 99999", "12345", "Branch: Main Street\nAccount: 12345\nAccount: 99999"},
		{"  account: old\r\nNote", "12345", "Account: 12345\r\nNote"},
		{"Accounts payable: Jo\nNote", "12345", "Account: 12345\nAccounts payable: Jo\nNote"},
	}
	for _, c := range cases {
		if got := withAccount(c.description, c.account); got != c.want {
			t.Errorf("withAccount(%q, %q) = %q, want %q", c.description, c.account, got, c.want)
		}
	}
}

// A vault server whose name now resolves to this machine is refused as the
// save connects, unless Rails lists its host as one inside the install.
func TestASaveReachesInsideOnlyAListedHost(t *testing.T) {
	port, reached := vaulttest.Server(t)
	t.Setenv("SERVERADDRESS", "https://localhost:"+port)
	t.Setenv("USERPRIVATEKEY", vaulttest.Key(t))
	t.Setenv("USERPASSWORD", vaulttest.Passphrase)
	work := func(context.Context, *api.Client) (string, error) { return "", nil }

	if err := withClient(work); err == nil || !strings.Contains(err.Error(), "private network") || reached.Load() != 0 {
		t.Fatalf("reached the server inside %d times: %v", reached.Load(), err)
	}
	t.Setenv("INTERNAL_HOSTS", "localhost:"+port)
	if withClient(work) == nil || reached.Load() == 0 {
		t.Error("the listed host was never reached, or signed in with a certificate no one trusts")
	}
}

// Security answers join any custom fields the entry has: the question in its
// metadata, the answer in its secret, the two matched by a fresh id.
func TestWithAnswers(t *testing.T) {
	metadata := map[string]any{"custom_fields": []any{map[string]any{"id": "kept", "metadata_key": "Old?"}}}
	secret := map[string]any{"custom_fields": []any{map[string]any{"id": "kept", "secret_value": "old"}}}
	withAnswers(metadata, secret, []answer{{"First pet?", "otter"}, {"Street?", "Quay"}})

	questions, values := metadata["custom_fields"].([]any), secret["custom_fields"].([]any)
	if len(questions) != 3 || len(values) != 3 {
		t.Fatalf("got %d questions and %d answers, want 3 of each", len(questions), len(values))
	}
	for i, want := range []answer{{"First pet?", "otter"}, {"Street?", "Quay"}} {
		question, value := questions[i+1].(map[string]any), values[i+1].(map[string]any)
		if question["id"] != value["id"] || question["metadata_key"] != want.Question || value["secret_value"] != want.Answer {
			t.Errorf("field %d: %v and %v, want %v", i, question, value, want)
		}
		if _, leaked := question["secret_value"]; leaked {
			t.Errorf("an answer is in the metadata: %v", question)
		}
	}

	fresh, freshSecret := map[string]any{}, map[string]any{}
	withAnswers(fresh, freshSecret, []answer{{"First pet?", "otter"}})
	if len(fresh["custom_fields"].([]any)) != 1 || len(freshSecret["custom_fields"].([]any)) != 1 {
		t.Error("an entry with no custom fields gets one")
	}
}

func TestCheckLines(t *testing.T) {
	for _, bad := range [][]answer{{{"Pet?", ""}}, {{"", "otter"}}, {{"Pet?\n", "otter"}}, {{"Pet?", "ot\rter"}}} {
		if checkLines("", bad) == nil {
			t.Errorf("%q was taken", bad)
		}
	}
	if checkLines("1\n2", nil) == nil || checkLines("12345", []answer{{"Pet?", "otter"}}) != nil {
		t.Error("an account is one line, and a whole answer is taken")
	}
}

// `passbolt-save update` replaces an existing entry's password in place and
// re-encrypts the secret for every user the entry is shared with, while
// `passbolt-save fill` still refuses any entry that already has a password.
func TestUpdateOverwritesInPlaceKeepingSharingWhileFillRefuses(t *testing.T) {
	bin := filepath.Join(t.TempDir(), "passbolt-save")
	build := exec.Command("go", "build", "-mod=readonly", "-o", bin, ".")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build passbolt-save: %v\n%s", err, out)
	}

	const (
		ownerID    = "11111111-1111-4111-8111-111111111111"
		sharedID   = "66666666-6666-4666-8666-666666666666"
		typeID     = "22222222-2222-4222-8222-222222222222"
		existingID = "44444444-4444-4444-8444-444444444444"
		challenge  = "gpgauthv1.3.0|36|55555555-5555-4555-8555-555555555555|gpgauthv1.3.0"
	)

	pgp := crypto.PGP()
	ownerKey, err := pgp.KeyGeneration().AddUserId("Owner", "owner@example.test").New().GenerateKey()
	if err != nil {
		t.Fatal("owner key generation failed")
	}
	defer ownerKey.ClearPrivateParams()
	sharedKey, err := pgp.KeyGeneration().AddUserId("Shared", "shared@example.test").New().GenerateKey()
	if err != nil {
		t.Fatal("shared key generation failed")
	}
	defer sharedKey.ClearPrivateParams()

	ownerPub, err := ownerKey.GetArmoredPublicKey()
	if err != nil {
		t.Fatal(err)
	}
	sharedPub, err := sharedKey.GetArmoredPublicKey()
	if err != nil {
		t.Fatal(err)
	}
	lockedOwner, err := pgp.LockKey(ownerKey, []byte(vaulttest.Passphrase))
	if err != nil {
		t.Fatal(err)
	}
	ownerPriv, err := lockedOwner.Armor()
	if err != nil {
		t.Fatal(err)
	}

	sealedChallenge := sealFixture(t, ownerKey, challenge)
	existingSecret := sealFixture(t, ownerKey, `{"password":"old-secret-password","description":"Account: 12345"}`)
	ownerUser := api.User{ID: ownerID, GPGKey: &api.GPGKey{ArmoredKey: ownerPub, Fingerprint: ownerKey.GetFingerprint()}}
	sharedUser := api.User{ID: sharedID, GPGKey: &api.GPGKey{ArmoredKey: sharedPub, Fingerprint: sharedKey.GetFingerprint()}}
	resourceType := api.ResourceType{ID: typeID, Slug: "password-and-description"}
	existingResource := api.Resource{ID: existingID, ResourceTypeID: typeID, Name: "Bank", Username: "maya-old", URI: "https://bank.example"}

	var putCount atomic.Int32
	var updatedReq api.Resource

	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body any
		status, message, code := "success", "", http.StatusOK
		route := r.Method + " " + r.URL.Path

		switch route {
		case "POST /auth/login.json":
			var login api.Login
			if json.NewDecoder(r.Body).Decode(&login) != nil || login.Auth == nil || login.Auth.KeyID != ownerKey.GetFingerprint() {
				status, code = "error", http.StatusForbidden
			} else if login.Auth.Token == "" {
				status, message, code = "error", "The authentication failed.", http.StatusUnauthorized
				w.Header().Set("X-GPGAuth-User-Auth-Token", url.QueryEscape(sealedChallenge))
			} else if login.Auth.Token == challenge {
				http.SetCookie(w, &http.Cookie{Name: "passbolt_session", Value: "fixture-session", Path: "/"})
				http.SetCookie(w, &http.Cookie{Name: "csrfToken", Value: "fixture-csrf", Path: "/"})
			} else {
				status, code = "error", http.StatusForbidden
			}
		case "POST /auth/logout.json":
			body = map[string]any{}
		case "GET /settings.json":
			body = map[string]any{"passbolt": map[string]any{"metadata": map[string]any{"defaultResourceType": "v4", "allowCreationOfV4Resources": true}}}
		case "GET /users/me.json":
			body = ownerUser
		case "GET /users.json":
			body = []api.User{ownerUser, sharedUser}
		case "GET /resource-types.json":
			body = []api.ResourceType{resourceType}
		case "GET /resource-types/" + typeID + ".json":
			body = resourceType
		case "GET /resources/" + existingID + ".json":
			body = existingResource
		case "GET /secrets/resource/" + existingID + ".json":
			body = api.Secret{ResourceID: existingID, UserID: ownerID, Data: existingSecret}
		case "PUT /resources/" + existingID + ".json":
			putCount.Add(1)
			if err := json.NewDecoder(r.Body).Decode(&updatedReq); err != nil {
				status, code = "error", http.StatusBadRequest
			} else {
				body = api.Resource{ID: existingID}
			}
		default:
			t.Errorf("unexpected Passbolt API route: %s", route)
			status, code = "error", http.StatusNotFound
		}

		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"header": map[string]any{"status": status, "message": message, "code": code},
			"body":   body,
		})
	}))
	server.Config.ErrorLog = log.New(io.Discard, "", 0)
	server.StartTLS()
	defer server.Close()

	caFile := filepath.Join(t.TempDir(), "fixture-ca.pem")
	if err := os.WriteFile(caFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw}), 0600); err != nil {
		t.Fatal(err)
	}
	host, port, err := net.SplitHostPort(server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}

	run := func(mode string, payload map[string]any) (string, string, error) {
		raw, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(bin, mode)
		cmd.Stdin = bytes.NewReader(raw)
		var stdout, stderr bytes.Buffer
		cmd.Stdout, cmd.Stderr = &stdout, &stderr
		cmd.Env = []string{
			"PATH=" + t.TempDir(),
			"HOME=" + t.TempDir(),
			"SERVERADDRESS=" + server.URL,
			"INTERNAL_HOSTS=" + net.JoinHostPort(host, port),
			"USERPRIVATEKEY=" + ownerPriv,
			"USERPASSWORD=" + vaulttest.Passphrase,
			"SSL_CERT_FILE=" + caFile,
		}
		err = cmd.Run()
		return stdout.String(), stderr.String(), err
	}

	// 1. fill still refuses an entry that already has a password and issues no PUT.
	_, fillStderr, fillErr := run("fill", map[string]any{
		"id": existingID, "username": "maya-new", "password": "updated-secret-password",
	})
	if fillErr == nil || !strings.Contains(fillStderr, "already has a password") {
		t.Fatalf("fill should refuse non-empty entry; err=%v stderr=%q", fillErr, fillStderr)
	}
	if putCount.Load() != 0 {
		t.Fatalf("fill sent %d PUT requests on non-empty entry, want 0", putCount.Load())
	}

	// 2. update overwrites in place and encrypts for every shared user, keeping sharing & description.
	stdout, stderr, err := run("update", map[string]any{
		"id": existingID, "username": "maya-new", "password": "updated-secret-password",
	})
	if err != nil {
		t.Fatalf("update failed: %v\nstderr: %s", err, stderr)
	}
	var out struct{ ID string }
	if err := json.Unmarshal([]byte(stdout), &out); err != nil || out.ID != existingID {
		t.Fatalf("update stdout = %q (err=%v), want id %q", stdout, err, existingID)
	}
	if putCount.Load() != 1 {
		t.Fatalf("update sent %d PUT requests, want 1", putCount.Load())
	}
	if updatedReq.Username != "maya-new" {
		t.Errorf("updated username = %q, want %q", updatedReq.Username, "maya-new")
	}
	if len(updatedReq.Secrets) != 2 {
		t.Fatalf("update carried %d encrypted secrets, want 2 (owner + shared user)", len(updatedReq.Secrets))
	}
	byUser := map[string]string{}
	for _, s := range updatedReq.Secrets {
		byUser[s.UserID] = s.Data
	}
	for label, pair := range map[string]struct {
		id  string
		key *crypto.Key
	}{"owner": {ownerID, ownerKey}, "shared": {sharedID, sharedKey}} {
		cipher, ok := byUser[pair.id]
		if !ok {
			t.Fatalf("missing encrypted secret for %s user %s", label, pair.id)
		}
		var doc map[string]string
		if err := json.Unmarshal([]byte(openFixture(t, pair.key, cipher)), &doc); err != nil {
			t.Fatalf("decode %s secret: %v", label, err)
		}
		if doc["password"] != "updated-secret-password" || doc["description"] != "Account: 12345" {
			t.Errorf("%s secret = %+v, want updated password and preserved description", label, doc)
		}
	}
}
