package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"

	"github.com/ProtonMail/gopenpgp/v3/crypto"
	"github.com/passbolt/go-passbolt/api"
)

func TestProductScreenMetadataReadsOnlyExactItemAndAllItsSites(t *testing.T) {
	f := newScreenVault(t)
	for _, tc := range []struct {
		id, name, kind string
		sites          []string
	}{
		{readerID, "Library", readerType, []string{"https://library.example"}},
		{readerV5ID, "Ledger", readerV5Type, []string{"https://ledger.example", "sign-in.ledger.example:8443/start"}},
	} {
		f.requests = nil
		value, err := f.vault.callOver(productCall{Operation: "metadata", ID: tc.id}, f)
		if err != nil {
			t.Fatal(err)
		}
		got := value.(resourceMetadata)
		if got.ID != tc.id || got.Name != tc.name || !slices.Equal(got.URIs, tc.sites) || got.VaultUserID != "" {
			t.Fatalf("wrong exact metadata: %+v", got)
		}
		if !slices.Equal(f.requests, []string{"/resources/" + tc.id + ".json", "/resource-types/" + tc.kind + ".json"}) {
			t.Fatalf("metadata reached unexpected paths: %v", f.requests)
		}
	}

	f.requests = nil
	value, err := f.vault.callOver(productCall{Operation: "list"}, f)
	if err != nil {
		t.Fatal(err)
	}
	listed := value.([]resourceMetadata)
	if len(listed) != 2 || listed[0].VaultUserID != "" || !slices.Equal(listed[1].URIs, []string{"https://ledger.example", "sign-in.ledger.example:8443/start"}) {
		t.Fatal("the list used for preflight lost a saved origin")
	}
	if !slices.Equal(f.requests, []string{"/resources.json", "/resource-types/" + readerV5Type + ".json"}) {
		t.Fatalf("list reached unexpected paths: %v", f.requests)
	}

	f.rows[readerID] = f.rows[readerV5ID]
	f.requests = nil
	if _, err := f.vault.callOver(productCall{Operation: "metadata", ID: readerID}, f); err == nil || len(f.requests) != 1 {
		t.Fatalf("a different response ID was accepted or led to other reads: %v", f.requests)
	}
}

func TestProductScreenMetadataUsesAuthenticatedAccountWithoutAnExtraLookup(t *testing.T) {
	f := newScreenVault(t)
	listed, err := f.vault.callOver(productCall{Operation: "list", IncludeVaultUser: true}, f)
	if err != nil {
		t.Fatal(err)
	}
	rows := listed.([]resourceMetadata)
	if len(rows) != 2 || rows[0].VaultUserID != readerUser || rows[1].VaultUserID != readerUser || f.userLookups != 1 {
		t.Fatal("exact list did not identify the account from its login")
	}
	f.requests = nil
	metadata, err := f.vault.callOver(productCall{Operation: "metadata", ID: readerID, IncludeVaultUser: true}, f)
	if err != nil {
		t.Fatal(err)
	}
	if metadata.(resourceMetadata).VaultUserID != readerUser || f.userLookups != 1 {
		t.Fatal("exact metadata did not identify the account from its reused login")
	}
	if !slices.Equal(f.requests, []string{"/resources/" + readerID + ".json", "/resource-types/" + readerType + ".json"}) {
		t.Fatalf("metadata reached unexpected paths: %v", f.requests)
	}
}

func TestProductScreenReadChecksSecretIdentityAndReturnsMetadataSeenAfterRead(t *testing.T) {
	f := newScreenVault(t)
	f.onSecret = func() {
		changed := f.rows[readerID]
		changed.URI = "https://changed.example"
		f.rows[readerID] = changed
	}
	req := productCall{Operation: "screen-read", ID: readerID, ExpectedVaultUser: readerUser}
	value, err := f.vault.callOver(req, f)
	if err != nil {
		t.Fatal(err)
	}
	got := value.(map[string]any)
	if got["id"] != readerID || got["password"] != "fictional-screen-secret" || !slices.Equal(got["uris"].([]string), []string{"https://changed.example"}) {
		t.Fatal("secret response did not carry the current bound resource metadata")
	}
	secretPath := "/secrets/resource/" + readerID + ".json"
	if !slices.Equal(f.requests, []string{secretPath, "/resources/" + readerID + ".json", "/resource-types/" + readerType + ".json"}) {
		t.Fatalf("secret request order or scope changed: %v", f.requests)
	}
	for _, ids := range [][2]string{{readerV5ID, readerUser}, {readerID, readerV5ID}, {"", readerUser}, {readerID, ""}} {
		f.requests = nil
		f.secret.ResourceID, f.secret.UserID = ids[0], ids[1]
		if _, err := f.vault.callOver(req, f); err == nil || !slices.Equal(f.requests, []string{secretPath}) {
			t.Fatalf("an unrelated or unbound secret response was accepted: %v", f.requests)
		}
	}
}

func TestProductScreenReadRejectsDifferentAuthenticatedAccountBeforeAnyResourceRead(t *testing.T) {
	f := newScreenVault(t)
	// The secret and login agree with each other, but not with the prior
	// metadata session's account. Exercise the same JSON as the Ruby binding.
	var req productCall
	if err := json.Unmarshal([]byte(`{"operation":"screen-read","id":"`+readerID+`","expected_vault_user":"`+readerV5ID+`"}`), &req); err != nil {
		t.Fatal(err)
	}
	if _, err := f.vault.callOver(req, f); err == nil || f.userLookups != 1 || len(f.requests) != 0 {
		t.Fatalf("a different account reached these vault paths: %v; account lookups: %d", f.requests, f.userLookups)
	}
}

type screenVaultFixture struct {
	t           *testing.T
	vault       productVault
	challenge   string
	rows        map[string]api.Resource
	secret      api.Secret
	onSecret    func()
	requests    []string
	userLookups int
}

func newScreenVault(t *testing.T) *screenVaultFixture {
	t.Helper()
	pgp := crypto.PGP()
	key, err := pgp.KeyGeneration().AddUserId("Fictional", "screen@example.test").New().GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	defer key.ClearPrivateParams()
	locked, err := pgp.LockKey(key, []byte(readerPassphrase))
	if err != nil {
		t.Fatal(err)
	}
	armor, err := locked.Armor()
	if err != nil {
		t.Fatal(err)
	}
	return &screenVaultFixture{
		t: t, vault: productVault{Origin: "https://fixture.example/vault", Key: armor, Passphrase: readerPassphrase},
		challenge: readerSeal(t, key, readerChallenge),
		rows: map[string]api.Resource{
			readerID: {ID: readerID, ResourceTypeID: readerType, Name: "Library", URI: "https://library.example"},
			readerV5ID: {ID: readerV5ID, ResourceTypeID: readerV5Type, MetadataKeyType: api.MetadataKeyTypeUserKey,
				Metadata: readerSeal(t, key, `{"object_type":"PASSBOLT_RESOURCE_METADATA","name":"Ledger","uri":"https://not-authorized.example","uris":["https://ledger.example","sign-in.ledger.example:8443/start"]}`)},
		},
		secret: api.Secret{ResourceID: readerID, UserID: readerUser, Data: readerSeal(t, key, `{"password":"fictional-screen-secret"}`)},
	}
}

func (f *screenVaultFixture) RoundTrip(r *http.Request) (*http.Response, error) {
	w := httptest.NewRecorder()
	path := strings.TrimPrefix(r.URL.Path, "/vault")
	var body any = map[string]any{}
	status, message, code := "success", "", http.StatusOK
	switch path {
	case "/auth/login.json":
		var login api.Login
		if json.NewDecoder(r.Body).Decode(&login) != nil || login.Auth == nil || login.Auth.KeyID == "" {
			f.t.Fatal("wrong fixture authentication shape")
		}
		if login.Auth.Token == "" {
			status, message, code = "error", "The authentication failed.", http.StatusUnauthorized
			w.Header().Set("X-GPGAuth-User-Auth-Token", url.QueryEscape(f.challenge))
		} else if login.Auth.Token == readerChallenge {
			http.SetCookie(w, &http.Cookie{Name: "passbolt_session", Value: "fictional"})
		} else {
			f.t.Fatal("wrong fixture challenge response")
		}
	case "/users/me.json":
		f.userLookups++
		body = api.User{ID: readerUser}
	case "/settings.json", "/auth/logout.json":
	case "/resource-types/" + readerType + ".json":
		body = api.ResourceType{ID: readerType, Slug: "password-and-description"}
	case "/resource-types/" + readerV5Type + ".json":
		body = api.ResourceType{ID: readerV5Type, Slug: "v5-default"}
	case "/resources.json":
		body = []api.Resource{f.rows[readerID], f.rows[readerV5ID]}
	case "/resources/" + readerID + ".json", "/resources/" + readerV5ID + ".json":
		body = f.rows[strings.TrimSuffix(strings.TrimPrefix(path, "/resources/"), ".json")]
	case "/secrets/resource/" + readerID + ".json":
		body = f.secret
		if f.onSecret != nil {
			f.onSecret()
		}
	default:
		f.t.Fatalf("unexpected fixture path: %s", path)
	}
	if strings.HasPrefix(path, "/resource") || strings.HasPrefix(path, "/secrets") {
		if cookie, err := r.Cookie("passbolt_session"); err != nil || cookie.Value != "fictional" {
			f.t.Fatal("vault read lacked its own authenticated session")
		}
		f.requests = append(f.requests, path)
	}
	w.WriteHeader(code)
	if err := json.NewEncoder(w).Encode(map[string]any{"header": map[string]any{"status": status, "message": message, "code": code}, "body": body}); err != nil {
		f.t.Fatal(err)
	}
	return w.Result(), nil
}
