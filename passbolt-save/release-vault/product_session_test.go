package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"

	"github.com/ProtonMail/gopenpgp/v3/crypto"
	"github.com/passbolt/go-passbolt/api"
)

type m = map[string]any

type sUser struct {
	id, chal, pw string
	v            productVault
	key          *crypto.Key
	in, out      int
}

type sFake struct {
	t                *testing.T
	origin           *url.URL
	mu               sync.Mutex
	byFP, ck         map[string]*sUser
	deny             bool
	rej, exp, noAuth int
}

func (f *sFake) ok(v any, err error) any {
	f.t.Helper()
	if err != nil {
		f.t.Fatal(err)
	}
	return v
}

func newSFake(t *testing.T, specs ...[3]string) (*sFake, []*sUser) {
	t.Helper()
	pgp, f := crypto.PGP(), &sFake{t: t, byFP: map[string]*sUser{}, ck: map[string]*sUser{}}
	f.origin = f.ok(url.Parse("https://fixture.example/vault")).(*url.URL)
	var us []*sUser
	for _, s := range specs {
		k := f.ok(pgp.KeyGeneration().AddUserId("F", s[0]+"@example.test").New().GenerateKey()).(*crypto.Key)
		t.Cleanup(func() { k.ClearPrivateParams() })
		a := f.ok(f.ok(pgp.LockKey(k, []byte(s[1]))).(*crypto.Key).Armor()).(string)
		u := &sUser{s[0], readerSeal(t, k, readerChallenge), s[2],
			productVault{Origin: f.origin.String(), Key: a, Passphrase: s[1]}, k, 0, 0}
		f.byFP[k.GetFingerprint()], us = u, append(us, u)
	}
	return f, us
}

func (f *sFake) RoundTrip(r *http.Request) (*http.Response, error) {
	p := strings.TrimPrefix(r.URL.Path, "/vault")
	f.mu.Lock()
	defer f.mu.Unlock()
	w, code, body := httptest.NewRecorder(), 200, any(m{})
	if p == "/auth/login.json" {
		var l api.Login
		if json.NewDecoder(r.Body).Decode(&l) != nil || l.Auth == nil || f.byFP[l.Auth.KeyID] == nil {
			code = 403
		} else if u := f.byFP[l.Auth.KeyID]; l.Auth.Token == "" && f.deny {
			u.in, code = u.in+1, 403
		} else if l.Auth.Token == "" {
			code = 401
			w.Header().Set("X-GPGAuth-User-Auth-Token", url.QueryEscape(u.chal))
		} else if l.Auth.Token == readerChallenge {
			u.in++
			tok := u.id + strings.Repeat("x", u.in)
			f.ck[tok] = u
			http.SetCookie(w, &http.Cookie{Name: "passbolt_session", Value: tok})
		} else {
			code = 403
		}
	} else if c, _ := r.Cookie("passbolt_session"); c == nil || f.ck[c.Value] == nil {
		f.noAuth, code = f.noAuth+1, 401
	} else {
		u := f.ck[c.Value]
		if rd := strings.HasPrefix(p, "/resources") || strings.HasPrefix(p, "/secrets/"); rd && f.rej > 0 {
			code = f.rej
		} else if rd && f.exp > 0 {
			f.exp, code = f.exp-1, 401
			delete(f.ck, c.Value)
		} else {
			row := api.Resource{ID: readerID, ResourceTypeID: readerType}
			switch p {
			case "/auth/logout.json":
				u.out++
				delete(f.ck, c.Value)
			case "/users/me.json":
				body = api.User{ID: u.id}
			case "/settings.json":
			case "/resources.json":
				body = []api.Resource{row}
			case "/resources/" + readerID + ".json":
				body = row
			case "/resource-types/" + readerType + ".json":
				body = api.ResourceType{ID: readerType, Slug: "password-and-description"}
			case "/secrets/resource/" + readerID + ".json":
				body = api.Secret{ResourceID: readerID, UserID: u.id, Data: readerSeal(f.t, u.key, `{"password":"`+u.pw+`"}`)}
			default:
				f.t.Errorf("unexpected %s", p)
				code = 403
			}
		}
	}
	h := m{"status": "success", "code": code}
	if code >= 400 {
		h["status"], h["message"] = "error", "The authentication failed."
	}
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(m{"header": h, "body": body})
	return w.Result(), nil
}

func (f *sFake) stats(u *sUser, l, o int) {
	f.t.Helper()
	f.mu.Lock()
	defer f.mu.Unlock()
	if u.in != l || u.out != o {
		f.t.Fatalf("stats=%d/%d want %d/%d", u.in, u.out, l, o)
	}
}

func (f *sFake) step(pv productVault, u *sUser, want string, l, o int) {
	f.t.Helper()
	raw, err := pv.callOver(productCall{Operation: "read", ID: readerID}, f)
	if (want == "") != (err != nil) || (want != "" && raw.(m)["password"] != want) {
		f.t.Fatalf("got %v err %v want %q", raw, err, want)
	}
	f.stats(u, l, o)
}

func TestProductSessionReuse(t *testing.T) {
	f, us := newSFake(t, [3]string{readerUser, "a-pass", "a-1"})
	uA, pv := us[0], us[0].v
	f.ok(pv.callOver(productCall{Operation: "list"}, f))
	f.ok(pv.callOver(productCall{Operation: "metadata", ID: readerID}, f))
	f.step(pv, uA, "a-1", 1, 0)
	uA.pw = "a-2"
	f.step(pv, uA, "a-2", 1, 0)
	f.rej = 403
	f.step(pv, uA, "", 1, 0)
	f.rej = 0
	f.step(pv, uA, "a-2", 1, 0)
	clear(f.ck)
	uA.pw = "a-3"
	f.step(pv, uA, "a-3", 2, 0)
	f.step(pv, uA, "a-3", 2, 0)
	clear(f.ck)
	f.deny = true
	f.step(pv, uA, "", 3, 0)
	f.deny, f.exp = false, 5
	f.step(pv, uA, "", 4, 0)
	f.exp = 0
	f.step(pv, uA, "a-3", 5, 0)
	f.exp = 5
	f.step(pv, uA, "", 6, 0)
	prev := f.noAuth
	f.exp = 0
	f.step(pv, uA, "a-3", 7, 0)
	if f.noAuth != prev {
		t.Fatalf("dead-cookie 401: %d->%d", prev, f.noAuth)
	}
	r := httptest.NewRequest("GET", pv.Origin+"/users/me.json", nil)
	for tok := range f.ck {
		r.AddCookie(&http.Cookie{Name: "passbolt_session", Value: tok})
	}
	if _, err := (&productTransport{origin: f.origin, wire: f}).RoundTrip(r); err == nil {
		t.Fatal("idle")
	}
}

func TestProductSessionIsolation(t *testing.T) {
	f, us := newSFake(t, [3]string{readerUser, "a-pass", "a-1"}, [3]string{"55555555-5555-4555-8555-555555555555", "b-pass", "b-1"})
	uA, uB, req := us[0], us[1], productCall{Operation: "read", ID: readerID}
	for mix := range 2 {
		goCh, wg := make(chan struct{}), sync.WaitGroup{}
		for i := range 8 {
			u := us[mix*(i%2)]
			wg.Go(func() {
				<-goCh
				if raw, err := u.v.callOver(req, f); err != nil || raw.(m)["password"] != u.pw {
					t.Errorf("got %v err %v", raw, err)
				}
			})
		}
		close(goCh)
		wg.Wait()
		f.stats(uA, 1, 0)
	}
	f.stats(uB, 1, 0)
	bad, other := uA.v, uA.v
	bad.Passphrase, other.InternalHosts = "wrong", "vault.example.test:443"
	f.step(bad, uA, "", 1, 0)
	f.step(other, uA, "a-1", 2, 0)
	if f.ok(uA.v.callOver(productCall{Operation: "screen-read", ID: readerID, ExpectedVaultUser: readerUser}, f)).(m)["password"] != "a-1" {
		t.Fatal("screen")
	}
	f.step(uA.v, uA, "a-1", 3, 1)
	st := &sessionStore{byKey: map[[32]byte]*vaultSession{}, limit: 1}
	for i, pv := range []productVault{uA.v, bad, uA.v, uB.v, uA.v} {
		if _, err := st.call(pv, f.origin, req, f); (err != nil) != (i == 1) || len(st.byKey) != 1 {
			t.Fatalf("cap[%d] %v %d", i, err, len(st.byKey))
		}
	}
	f.stats(uA, 5, 1)
	f.stats(uB, 2, 0)
}

func TestSessionNonUUIDUser(t *testing.T) {
	f, us := newSFake(t, [3]string{"not-uuid", "c", "p"})
	st := &sessionStore{byKey: map[[32]byte]*vaultSession{}}
	if _, err := st.call(us[0].v, f.origin, productCall{Operation: "list"}, f); err != errProduct || len(st.byKey) != 0 {
		t.Fatalf("err=%v len=%d", err, len(st.byKey))
	}
}
