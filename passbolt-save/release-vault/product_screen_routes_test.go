package main

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

type productProbeWire func(*http.Request) (*http.Response, error)

func (wire productProbeWire) RoundTrip(r *http.Request) (*http.Response, error) { return wire(r) }

func TestProductScreenMetadataTransportCannotReadSecrets(t *testing.T) {
	origin, _ := url.Parse("https://fixture.example/vault")
	var reached int
	guard := productTransport{origin: origin, operation: "metadata", id: readerID, deadline: time.Now().Add(time.Second),
		wire: productProbeWire(func(*http.Request) (*http.Response, error) { reached++; return nil, errProduct })}
	for _, path := range []string{
		"/secrets/resource/" + readerID + ".json",
		"/secrets/resource/" + readerV5ID + ".json",
		"/resources.json",
		"/resources/" + readerV5ID + ".json",
		"/resources/" + readerID + ".json?contain%5Bsecret%5D=true",
	} {
		reached = 0
		req := httptest.NewRequest(http.MethodGet, origin.String()+path, nil)
		if _, err := guard.RoundTrip(req); err == nil || reached != 0 {
			t.Errorf("metadata reached an unauthorized path %d times: %s", reached, path)
		}
	}
}
