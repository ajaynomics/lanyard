package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"testing"
)

// Holds the Go side of the shared JSON request contract with
// DurableAssistants::Passbolt::Native.call: decodes the shared testdata
// literal strictly with DisallowUnknownFields into ProductVaultRead's request
// type so any renamed or unknown key fails immediately.
func TestProductVaultReadDecodesSharedNativeExchangeContract(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "native_exchange_request.json"))
	if err != nil {
		t.Fatalf("read shared contract fixture: %v", err)
	}

	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()

	var req productRequest
	if err := dec.Decode(&req); err != nil {
		t.Fatalf("strict decode into ProductVaultRead request type failed: %v", err)
	}
	if err := dec.Decode(&struct{}{}); err != io.EOF {
		t.Fatalf("unexpected trailing JSON after request object: %v", err)
	}

	if req.Origin != "https://vault.example.test" {
		t.Errorf("Origin = %q, want %q", req.Origin, "https://vault.example.test")
	}
	if req.Key != "fixture-private-key" {
		t.Errorf("Key = %q, want %q", req.Key, "fixture-private-key")
	}
	if req.Passphrase != "fixture-passphrase" {
		t.Errorf("Passphrase = %q, want %q", req.Passphrase, "fixture-passphrase")
	}
	if req.Operation != "screen-read" {
		t.Errorf("Operation = %q, want %q", req.Operation, "screen-read")
	}
	if req.ID != "22222222-2222-4222-8222-222222222222" {
		t.Errorf("ID = %q, want %q", req.ID, "22222222-2222-4222-8222-222222222222")
	}
	if req.InternalHosts != "vault.example.test:443" {
		t.Errorf("InternalHosts = %q, want %q", req.InternalHosts, "vault.example.test:443")
	}
	if !req.IncludeVaultUser {
		t.Errorf("IncludeVaultUser = %v, want true", req.IncludeVaultUser)
	}
	if req.ExpectedVaultUser != "11111111-1111-4111-8111-111111111111" {
		t.Errorf("ExpectedVaultUser = %q, want %q", req.ExpectedVaultUser, "11111111-1111-4111-8111-111111111111")
	}
}
