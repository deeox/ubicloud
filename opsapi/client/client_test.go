package client

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
)

func newTestClient(t *testing.T, handler http.HandlerFunc) *ClientWithResponses {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)

	token := func(_ context.Context, req *http.Request) error {
		req.Header.Set("Authorization", "Bearer test-token")
		return nil
	}
	c, err := NewClientWithResponses(server.URL, WithRequestEditorFn(token))
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestGetVersion(t *testing.T) {
	c := newTestClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/version" || r.Header.Get("Authorization") != "Bearer test-token" {
			t.Errorf("unexpected request: %s %q", r.URL.Path, r.Header.Get("Authorization"))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"commit":"v1.2.3-pgAwsAmi+456"}`))
	})

	res, err := c.GetVersionWithResponse(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if res.JSON200 == nil || res.JSON200.Commit == nil || *res.JSON200.Commit != "v1.2.3-pgAwsAmi+456" {
		t.Fatalf("unexpected response: %s", res.Body)
	}
}

func TestListPostgresSendsFilters(t *testing.T) {
	c := newTestClient(t, func(w http.ResponseWriter, r *http.Request) {
		if got := r.URL.Query().Get("region"); r.URL.Path != "/postgres" || got != "us-central1" {
			t.Errorf("unexpected request: %s region=%q", r.URL.Path, got)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"items":[{"location":"us-central1","name":"pg","tags":[],"ubid":"pg000000000000000000000000"}],"total":7}`))
	})

	region := "us-central1"
	res, err := c.ListPostgresWithResponse(context.Background(), &ListPostgresParams{Region: &region})
	if err != nil {
		t.Fatal(err)
	}
	if res.JSON200 == nil || res.JSON200.Total != 7 || len(res.JSON200.Items) != 1 {
		t.Fatalf("unexpected response: %s", res.Body)
	}
}

func TestErrorResponse(t *testing.T) {
	c := newTestClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/object/pj000000000000000000000000" {
			t.Errorf("unexpected request: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error":{"code":403,"type":"Forbidden","message":"denied"}}`))
	})

	res, err := c.GetObjectWithResponse(context.Background(), "pj000000000000000000000000")
	if err != nil {
		t.Fatal(err)
	}
	if res.JSON200 != nil || res.JSONDefault == nil || res.JSONDefault.Error.Type != "Forbidden" {
		t.Fatalf("unexpected response: %s", res.Body)
	}
}

func TestGetOpenapiParsesTheDocument(t *testing.T) {
	document, err := os.ReadFile("../openapi.yml")
	if err != nil {
		t.Fatal(err)
	}
	c := newTestClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/yaml")
		_, _ = w.Write(document)
	})

	res, err := c.GetOpenapiWithResponse(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if res.YAML200 == nil {
		t.Fatalf("document was not parsed")
	}
	parsed, ok := (*res.YAML200).(map[interface{}]interface{})
	if !ok || parsed["openapi"] != "3.0.3" {
		t.Fatalf("unexpected document: %T", *res.YAML200)
	}
	if string(res.Body) != string(document) {
		t.Fatalf("body differs from the document")
	}
}
