package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

func TestValidateLoopbackAddr(t *testing.T) {
	valid := []string{"127.0.0.1:9001", "127.0.0.1:19102", "127.0.0.1:51423"}
	for _, a := range valid {
		if err := validateLoopbackAddr(a); err != nil {
			t.Fatalf("expected valid addr %q, got %v", a, err)
		}
	}
	invalid := []string{"0.0.0.0:9001", "192.168.1.1:9001", "127.0.0.1:80", "127.0.0.1:70000", "bad"}
	for _, a := range invalid {
		if err := validateLoopbackAddr(a); err == nil {
			t.Fatalf("expected error for addr %q", a)
		}
	}
}

func TestAllowsGzip(t *testing.T) {
	cases := map[string]bool{
		"":                         true,
		"gzip":                     true,
		"deflate, gzip;q=0.5, br":  true,
		"gzip;q=0":                 false,
		"br, deflate":              false,
		"gzip;q=invalid":           false,
	}
	for header, want := range cases {
		if got := allowsGzip(header); got != want {
			t.Fatalf("allowsGzip(%q) = %v, want %v", header, got, want)
		}
	}
}

func TestWrapGzipWithFillerRoundTrip(t *testing.T) {
	pr, pw := io.Pipe()
	cfg := defaultConfig()
	cfg.Interval = 20 * time.Millisecond
	cfg.BurstBytes = 50
	stats := &streamStats{}
	limiter := newFillerLimiter(cfg, stats)

	wrapped := wrapGzip(context.Background(), pr, cfg, stats, limiter)
	defer wrapped.Close()

	go func() {
		_, _ = pw.Write([]byte("hello-"))
		time.Sleep(50 * time.Millisecond)
		_, _ = pw.Write([]byte("world"))
		_ = pw.Close()
	}()

	zr, err := gzip.NewReader(wrapped)
	if err != nil {
		t.Fatalf("gzip.NewReader: %v", err)
	}
	defer zr.Close()

	got, err := io.ReadAll(zr)
	if err != nil {
		t.Fatalf("ReadAll: %v", err)
	}
	if !bytes.Equal(got, []byte("hello-world")) {
		t.Fatalf("got %q, want %q", got, "hello-world")
	}
	if stats.FillerBytes.Load() == 0 {
		t.Fatalf("expected filler bytes to be emitted after quiet interval")
	}
}

func TestHealthAndStatsEndpoints(t *testing.T) {
	target, _ := url.Parse("http://127.0.0.1:9001")
	stats := &streamStats{}
	handler := streamHTTPHandler(newStreamProxy(target, defaultConfig(), stats), stats, true)

	req := httptest.NewRequest(http.MethodGet, "/__gzip_stream_health", nil)
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("health status = %d, want 204", rec.Code)
	}

	req2 := httptest.NewRequest(http.MethodGet, "/__gzip_stream_stats", nil)
	rec2 := httptest.NewRecorder()
	handler.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("stats status = %d, want 200", rec2.Code)
	}
}
