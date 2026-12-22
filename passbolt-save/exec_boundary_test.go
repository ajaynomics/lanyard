package main

import (
	"bytes"
	"debug/elf"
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
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/ProtonMail/gopenpgp/v3/crypto"
	"github.com/ajaynomics/durable-assistants/passbolt-save/vaultdial/vaulttest"
	"github.com/passbolt/go-passbolt/api"
)

// Proves passbolt-save talks directly to Passbolt over HTTPS with no child
// exec carrying the password: the compiled binary links no process-exec
// symbols, and running both `save` and `fill` against a loopback httptest
// Passbolt server delivers the PGP-encrypted password with empty
// /proc/<pid>/task/*/children and no password in /proc/<pid>/cmdline or
// /proc/<pid>/environ.
func TestSaveAndFillUseNoChildExecAndKeepPasswordOffArgv(t *testing.T) {
	bin := filepath.Join(t.TempDir(), "passbolt-save")
	build := exec.Command("go", "build", "-mod=readonly", "-o", bin, ".")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build passbolt-save: %v\n%s", err, out)
	}
	assertNoExecSymbols(t, bin)

	const (
		userID     = "11111111-1111-4111-8111-111111111111"
		typeID     = "22222222-2222-4222-8222-222222222222"
		createdID  = "33333333-3333-4333-8333-333333333333"
		existingID = "44444444-4444-4444-8444-444444444444"
		challenge  = "gpgauthv1.3.0|36|55555555-5555-4555-8555-555555555555|gpgauthv1.3.0"
		saveMarker = "fixture-save-password"
		fillMarker = "fixture-fill-password"
	)

	pgp := crypto.PGP()
	key, err := pgp.KeyGeneration().AddUserId("Fixture", "fixture@example.test").New().GenerateKey()
	if err != nil {
		t.Fatal("fixture key generation failed")
	}
	defer key.ClearPrivateParams()

	pubArmor, err := key.GetArmoredPublicKey()
	if err != nil {
		t.Fatal("fixture public key armor failed")
	}
	locked, err := pgp.LockKey(key, []byte(vaulttest.Passphrase))
	if err != nil {
		t.Fatal("fixture key lock failed")
	}
	privArmor, err := locked.Armor()
	if err != nil {
		t.Fatal("fixture private key armor failed")
	}

	sealedChallenge := sealFixture(t, key, challenge)
	emptySecret := sealFixture(t, key, `{"password":"","description":""}`)
	user := api.User{ID: userID, GPGKey: &api.GPGKey{ArmoredKey: pubArmor, Fingerprint: key.GetFingerprint()}}
	resourceType := api.ResourceType{ID: typeID, Slug: "password-and-description"}
	existingResource := api.Resource{ID: existingID, ResourceTypeID: typeID, Name: "Bank", URI: "https://bank.example"}

	var activePID atomic.Int32
	var activeMarker atomic.Value
	var procChecks atomic.Int32
	var pidReady chan struct{}
	var savedPlaintext, filledPlaintext string

	inspectLiveProcess := func(t *testing.T) {
		t.Helper()
		<-pidReady
		pid := int(activePID.Load())
		marker, _ := activeMarker.Load().(string)
		if pid <= 0 || marker == "" {
			t.Errorf("live passbolt-save pid/marker not set during request")
			return
		}
		procDir := filepath.Join("/proc", strconv.Itoa(pid))
		cmdline, err := os.ReadFile(filepath.Join(procDir, "cmdline"))
		if err != nil {
			t.Errorf("reading %s/cmdline: %v", procDir, err)
			return
		}
		if bytes.Contains(cmdline, []byte(marker)) || bytes.Contains(cmdline, []byte(vaulttest.Passphrase)) {
			t.Errorf("secret leaked into /proc/%d/cmdline", pid)
		}
		environ, err := os.ReadFile(filepath.Join(procDir, "environ"))
		if err != nil {
			t.Errorf("reading %s/environ: %v", procDir, err)
			return
		}
		if bytes.Contains(environ, []byte(marker)) {
			t.Errorf("entry password leaked into /proc/%d/environ", pid)
		}
		childFiles, err := filepath.Glob(filepath.Join(procDir, "task", "*", "children"))
		if err != nil || len(childFiles) == 0 {
			t.Errorf("inspecting %s/task/*/children: %v (%d files)", procDir, err, len(childFiles))
			return
		}
		for _, childFile := range childFiles {
			data, err := os.ReadFile(childFile)
			if err != nil {
				continue
			}
			if strings.TrimSpace(string(data)) != "" {
				t.Errorf("passbolt-save spawned child process(es): %s", strings.TrimSpace(string(data)))
			}
		}
		procChecks.Add(1)
	}

	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body any
		status, message, code := "success", "", http.StatusOK
		route := r.Method + " " + r.URL.Path

		switch route {
		case "POST /auth/login.json":
			var login api.Login
			if json.NewDecoder(r.Body).Decode(&login) != nil || login.Auth == nil || login.Auth.KeyID != key.GetFingerprint() {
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
			body = map[string]any{
				"passbolt": map[string]any{
					"metadata": map[string]any{
						"defaultResourceType":       "v4",
						"allowCreationOfV4Resources": true,
					},
				},
			}
		case "GET /users/me.json":
			body = user
		case "GET /users.json":
			body = []api.User{user}
		case "GET /resource-types.json":
			body = []api.ResourceType{resourceType}
		case "GET /resource-types/" + typeID + ".json":
			body = resourceType
		case "GET /resources/" + existingID + ".json":
			body = existingResource
		case "GET /secrets/resource/" + existingID + ".json":
			body = api.Secret{ResourceID: existingID, UserID: userID, Data: emptySecret}
		case "POST /resources.json":
			inspectLiveProcess(t)
			var req api.Resource
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode create resource: %v", err)
				status, code = "error", http.StatusBadRequest
			} else if len(req.Secrets) != 1 {
				t.Errorf("create resource carried %d secrets, want 1", len(req.Secrets))
				status, code = "error", http.StatusBadRequest
			} else {
				savedPlaintext = openFixture(t, key, req.Secrets[0].Data)
				body = api.Resource{ID: createdID}
			}
		case "PUT /resources/" + existingID + ".json":
			inspectLiveProcess(t)
			var req api.Resource
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode update resource: %v", err)
				status, code = "error", http.StatusBadRequest
			} else if len(req.Secrets) != 1 {
				t.Errorf("update resource carried %d secrets, want 1", len(req.Secrets))
				status, code = "error", http.StatusBadRequest
			} else {
				filledPlaintext = openFixture(t, key, req.Secrets[0].Data)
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
		t.Fatal("writing fixture CA failed")
	}
	host, port, err := net.SplitHostPort(server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	emptyPath := t.TempDir()

	runBinary := func(args []string, stdinPayload map[string]any, marker string) string {
		t.Helper()
		rawInput, err := json.Marshal(stdinPayload)
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(bin, args...)
		cmd.Stdin = bytes.NewReader(rawInput)
		var stdout, stderr bytes.Buffer
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
		cmd.Env = []string{
			"PATH=" + emptyPath,
			"HOME=" + t.TempDir(),
			"SERVERADDRESS=" + server.URL,
			"INTERNAL_HOSTS=" + net.JoinHostPort(host, port),
			"USERPRIVATEKEY=" + privArmor,
			"USERPASSWORD=" + vaulttest.Passphrase,
			"SSL_CERT_FILE=" + caFile,
		}
		activeMarker.Store(marker)
		pidReady = make(chan struct{})
		if err := cmd.Start(); err != nil {
			close(pidReady)
			t.Fatalf("start passbolt-save %v: %v", args, err)
		}
		activePID.Store(int32(cmd.Process.Pid))
		close(pidReady)
		err = cmd.Wait()
		activePID.Store(0)
		if err != nil {
			t.Fatalf("passbolt-save %v failed: %v\nstderr: %s", args, err, stderr.String())
		}
		var out struct{ ID string }
		if err := json.Unmarshal(stdout.Bytes(), &out); err != nil {
			t.Fatalf("decode stdout %q: %v", stdout.String(), err)
		}
		return out.ID
	}

	gotSaveID := runBinary(nil, map[string]any{
		"name":     "Library",
		"uri":      "https://library.example",
		"username": "maya",
		"password": saveMarker,
		"account":  "acct-42",
	}, saveMarker)
	if gotSaveID != createdID {
		t.Fatalf("save returned id %q, want %q", gotSaveID, createdID)
	}
	var savedDoc map[string]string
	if err := json.Unmarshal([]byte(savedPlaintext), &savedDoc); err != nil {
		t.Fatalf("decode decrypted saved secret: %v", err)
	}
	if savedDoc["password"] != saveMarker || savedDoc["description"] != "Account: acct-42" {
		t.Fatalf("unexpected decrypted saved secret: %+v", savedDoc)
	}

	gotFillID := runBinary([]string{"fill"}, map[string]any{
		"id":       existingID,
		"username": "maya",
		"password": fillMarker,
		"account":  "acct-99",
	}, fillMarker)
	if gotFillID != existingID {
		t.Fatalf("fill returned id %q, want %q", gotFillID, existingID)
	}
	var filledDoc map[string]string
	if err := json.Unmarshal([]byte(filledPlaintext), &filledDoc); err != nil {
		t.Fatalf("decode decrypted filled secret: %v", err)
	}
	if filledDoc["password"] != fillMarker || filledDoc["description"] != "Account: acct-99" {
		t.Fatalf("unexpected decrypted filled secret: %+v", filledDoc)
	}

	if procChecks.Load() != 2 {
		t.Fatalf("expected 2 live /proc checks (save + fill), got %d", procChecks.Load())
	}
}

func assertNoExecSymbols(t *testing.T, binaryPath string) {
	t.Helper()
	file, err := elf.Open(binaryPath)
	if err != nil {
		t.Fatalf("open ELF %s: %v", binaryPath, err)
	}
	defer file.Close()

	symbols, err := file.Symbols()
	if err != nil {
		t.Fatalf("read ELF symbols: %v", err)
	}
	var sawMainSave, sawMainFill bool
	forbidden := []string{"os/exec.", "os.StartProcess", "syscall.ForkExec", "syscall.Exec"}
	for _, sym := range symbols {
		if sym.Name == "main.save" {
			sawMainSave = true
		}
		if sym.Name == "main.fill" {
			sawMainFill = true
		}
		for _, prefix := range forbidden {
			if strings.HasPrefix(sym.Name, prefix) || sym.Name == prefix {
				t.Errorf("passbolt-save links process-exec symbol %q", sym.Name)
			}
		}
	}
	if !sawMainSave || !sawMainFill {
		t.Fatalf("ELF symbol table missing main.save/main.fill (binary stripped?)")
	}
}

func sealFixture(t *testing.T, key *crypto.Key, value string) string {
	t.Helper()
	enc, err := crypto.PGP().Encryption().Recipient(key).New()
	if err != nil {
		t.Fatal("fixture encryptor setup failed")
	}
	msg, err := enc.Encrypt([]byte(value))
	if err != nil {
		t.Fatal("fixture encryption failed")
	}
	armor, err := msg.Armor()
	if err != nil {
		t.Fatal("fixture armor failed")
	}
	return armor
}

func openFixture(t *testing.T, key *crypto.Key, armor string) string {
	t.Helper()
	dec, err := crypto.PGP().Decryption().DecryptionKey(key).New()
	if err != nil {
		t.Fatal("fixture decryptor setup failed")
	}
	msg, err := dec.Decrypt([]byte(armor), crypto.Armor)
	if err != nil {
		t.Fatalf("fixture decryption failed: %v", err)
	}
	return msg.String()
}
