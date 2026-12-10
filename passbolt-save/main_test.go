package main

import (
	"context"
	"strings"
	"testing"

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
