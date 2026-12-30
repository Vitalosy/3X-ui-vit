// Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
// Loopback gzip streaming adapter for CDN-fronted XHTTP downlinks.
// Uses stored DEFLATE (NoCompression) + sync flush + bounded empty stored DEFLATE
// blocks after quiet intervals so CDN edge buffers flush without breaking gzip.
package main

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type streamConfig struct {
	Interval       time.Duration
	BurstBytes     int
	BurstsPerEpoch int
	MaxDownlinks   int
	GlobalRate     int64
	GlobalBurst    int64
	StreamRate     int64
	StreamBurst    int64
}

func defaultConfig() streamConfig {
	return streamConfig{
		Interval:       500 * time.Millisecond,
		BurstBytes:     4100,
		BurstsPerEpoch: 1,
		MaxDownlinks:   128,
		GlobalRate:     256 << 10,
		GlobalBurst:    1 << 20,
		StreamRate:     8 << 10,
		StreamBurst:    16 << 10,
	}
}

type streamStats struct {
	PayloadBytes     atomic.Int64
	EncodedBodyBytes atomic.Int64
	FillerBytes      atomic.Int64
	FillerReserved   atomic.Int64
	Wrapped          atomic.Int64
	Bypassed         atomic.Int64
	ActiveReaders    atomic.Int64
	ActiveWriters    atomic.Int64
	ActiveWatchers   atomic.Int64
	ReadErrors       atomic.Int64
	CapacityBypassed atomic.Int64
	TokenDeferrals   atomic.Int64
}

func (s *streamStats) snapshot() map[string]int64 {
	return map[string]int64{
		"payloadBytes":     s.PayloadBytes.Load(),
		"encodedBodyBytes": s.EncodedBodyBytes.Load(),
		"fillerBytes":      s.FillerBytes.Load(),
		"fillerReserved":   s.FillerReserved.Load(),
		"wrapped":          s.Wrapped.Load(),
		"bypassed":         s.Bypassed.Load(),
		"activeReaders":    s.ActiveReaders.Load(),
		"activeWriters":    s.ActiveWriters.Load(),
		"activeWatchers":   s.ActiveWatchers.Load(),
		"readErrors":       s.ReadErrors.Load(),
		"capacityBypassed": s.CapacityBypassed.Load(),
		"tokenDeferrals":   s.TokenDeferrals.Load(),
	}
}

type tokenBucket struct {
	tokens, rate, capacity float64
	at                     time.Time
}

func newBucket(rate, burst int64, now time.Time) tokenBucket {
	return tokenBucket{tokens: float64(burst), rate: float64(rate), capacity: float64(burst), at: now}
}

func (b *tokenBucket) refill(now time.Time) {
	if now.After(b.at) {
		b.tokens += now.Sub(b.at).Seconds() * b.rate
		if b.tokens > b.capacity {
			b.tokens = b.capacity
		}
		b.at = now
	}
}

func (b *tokenBucket) delay(n float64) time.Duration {
	if b.tokens >= n {
		return 0
	}
	wait := time.Duration((n - b.tokens) / b.rate * float64(time.Second))
	if wait < 10*time.Millisecond {
		wait = 10 * time.Millisecond
	}
	return wait
}

type fillerLimiter struct {
	mu     sync.Mutex
	global tokenBucket
	stats  *streamStats
}

func newFillerLimiter(cfg streamConfig, stats *streamStats) *fillerLimiter {
	return &fillerLimiter{
		global: newBucket(cfg.GlobalRate, cfg.GlobalBurst, time.Now()),
		stats:  stats,
	}
}

func (l *fillerLimiter) reserve(stream *tokenBucket, n int, now time.Time) (bool, time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.global.refill(now)
	stream.refill(now)
	wait := l.global.delay(float64(n))
	if d := stream.delay(float64(n)); d > wait {
		wait = d
	}
	if wait > 0 {
		return false, wait
	}
	l.global.tokens -= float64(n)
	stream.tokens -= float64(n)
	l.stats.FillerReserved.Add(int64(n))
	return true, 0
}

// emptyBlocks produces n bytes of non-final empty stored DEFLATE blocks (RFC 1951).
// n must be a multiple of 5. Must be written only after a gzip sync flush.
func emptyBlocks(n int) []byte {
	b := make([]byte, n)
	for i := 0; i < n; i += 5 {
		b[i+3] = 255
		b[i+4] = 255
	}
	return b
}

type onceBody struct {
	io.ReadCloser
	once sync.Once
}

func (b *onceBody) Close() error {
	var err error
	b.once.Do(func() { err = b.ReadCloser.Close() })
	return err
}

type codedBody struct {
	*io.PipeReader
	cancel context.CancelFunc
	source *onceBody
	once   sync.Once
}

func (b *codedBody) Close() error {
	var err error
	b.once.Do(func() {
		b.cancel()
		_ = b.source.Close()
		err = b.PipeReader.Close()
	})
	return err
}

type readResult struct {
	data []byte
	err  error
}

type countWriter struct {
	target io.Writer
	stats  *streamStats
}

func (w countWriter) Write(b []byte) (int, error) {
	n, err := w.target.Write(b)
	w.stats.EncodedBodyBytes.Add(int64(n))
	return n, err
}

func wrapGzip(ctx context.Context, source io.ReadCloser, cfg streamConfig, stats *streamStats, limiter *fillerLimiter) io.ReadCloser {
	flowBucket := newBucket(cfg.StreamRate, cfg.StreamBurst, time.Now())
	ctx, cancel := context.WithCancel(ctx)
	pr, pw := io.Pipe()
	src := &onceBody{ReadCloser: source}
	stopWatch := make(chan struct{})

	stats.ActiveWatchers.Add(1)
	go func() {
		defer stats.ActiveWatchers.Add(-1)
		select {
		case <-ctx.Done():
			_ = src.Close()
			_ = pw.CloseWithError(ctx.Err())
		case <-stopWatch:
		}
	}()

	queue := make(chan readResult, 2)
	stats.ActiveReaders.Add(1)
	go func() {
		defer stats.ActiveReaders.Add(-1)
		defer close(queue)
		buf := make([]byte, 32<<10)
		for {
			n, err := src.Read(buf)
			if n == 0 && err == nil {
				select {
				case <-ctx.Done():
					return
				default:
				}
				continue
			}
			r := readResult{data: append([]byte(nil), buf[:n]...), err: err}
			select {
			case queue <- r:
			case <-ctx.Done():
				return
			}
			if err != nil {
				return
			}
		}
	}()

	stats.ActiveWriters.Add(1)
	go func() {
		defer stats.ActiveWriters.Add(-1)
		defer close(stopWatch)
		defer src.Close()
		out := countWriter{target: pw, stats: stats}
		gz, err := gzip.NewWriterLevel(out, gzip.NoCompression)
		if err != nil {
			_ = pw.CloseWithError(err)
			cancel()
			return
		}
		timer := time.NewTimer(time.Hour)
		if !timer.Stop() {
			<-timer.C
		}
		defer timer.Stop()
		var pulse <-chan time.Time
		var remaining int
		arm := func() {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			pulse = nil
			if remaining > 0 {
				timer.Reset(cfg.Interval)
				pulse = timer.C
			}
		}
		fail := func(e error) {
			stats.ReadErrors.Add(1)
			_ = pw.CloseWithError(e)
			cancel()
		}
		for {
			select {
			case <-ctx.Done():
				_ = pw.CloseWithError(ctx.Err())
				return
			case r, ok := <-queue:
				if !ok {
					fail(io.ErrUnexpectedEOF)
					return
				}
				if len(r.data) > 0 {
					n, e := gz.Write(r.data)
					stats.PayloadBytes.Add(int64(n))
					if e != nil {
						fail(e)
						return
					}
					if e = gz.Flush(); e != nil {
						fail(e)
						return
					}
					remaining = cfg.BurstsPerEpoch
					arm()
				}
				if r.err != nil {
					if r.err == io.EOF {
						if e := gz.Close(); e != nil {
							_ = pw.CloseWithError(e)
							return
						}
						_ = pw.Close()
						return
					}
					fail(r.err)
					return
				}
			case <-pulse:
				pulse = nil
				if ok, wait := limiter.reserve(&flowBucket, cfg.BurstBytes, time.Now()); !ok {
					stats.TokenDeferrals.Add(1)
					timer.Reset(wait)
					pulse = timer.C
					continue
				}
				if e := gz.Flush(); e != nil {
					fail(e)
					return
				}
				n, e := out.Write(emptyBlocks(cfg.BurstBytes))
				stats.FillerBytes.Add(int64(n))
				if e != nil {
					fail(e)
					return
				}
				remaining--
				arm()
			}
		}
	}()

	return &codedBody{PipeReader: pr, cancel: cancel, source: src}
}

type requestMeta struct {
	codingAllowed bool
	downlink      bool
}

type metaKey struct{}

func allowsGzip(value string) bool {
	if value == "" {
		return true
	}
	for _, entry := range strings.Split(value, ",") {
		parts := strings.Split(entry, ";")
		coding := strings.ToLower(strings.TrimSpace(parts[0]))
		q := 1.0
		for _, p := range parts[1:] {
			p = strings.TrimSpace(p)
			if strings.HasPrefix(p, "q=") {
				v, err := strconv.ParseFloat(strings.TrimSpace(p[2:]), 64)
				if err != nil {
					return false
				}
				q = v
			}
		}
		if coding == "gzip" {
			return q > 0
		}
	}
	return false
}

func isDownlinkRequest(r *http.Request) bool {
	q := r.URL.Query()
	return r.Method == http.MethodGet &&
		r.Header.Get("Range") == "" &&
		!q.Has("part") &&
		!q.Has("seq") &&
		(r.Body == nil || r.Body == http.NoBody || r.ContentLength == 0)
}

type releaseBody struct {
	io.ReadCloser
	once    sync.Once
	release func()
}

func (b *releaseBody) Close() error {
	err := b.ReadCloser.Close()
	b.once.Do(b.release)
	return err
}

func newStreamProxy(target *url.URL, cfg streamConfig, stats *streamStats) http.Handler {
	proxy := httputil.NewSingleHostReverseProxy(target)
	director := proxy.Director
	proxy.Director = func(r *http.Request) {
		director(r)
		r.Header.Set("Accept-Encoding", "identity")
	}
	proxy.Transport = &http.Transport{
		Proxy:                 nil,
		DisableCompression:    true,
		MaxIdleConns:          16,
		MaxIdleConnsPerHost:   8,
		IdleConnTimeout:       15 * time.Second,
		ResponseHeaderTimeout: 5 * time.Second,
		DialContext: (&net.Dialer{
			Timeout:   3 * time.Second,
			KeepAlive: 15 * time.Second,
		}).DialContext,
	}
	proxy.FlushInterval = -1

	slots := make(chan struct{}, cfg.MaxDownlinks)
	limiter := newFillerLimiter(cfg, stats)

	proxy.ModifyResponse = func(resp *http.Response) error {
		meta, _ := resp.Request.Context().Value(metaKey{}).(requestMeta)
		if !meta.codingAllowed ||
			!meta.downlink ||
			resp.StatusCode != http.StatusOK ||
			resp.ContentLength >= 0 ||
			resp.Header.Get("Content-Length") != "" ||
			resp.Header.Get("Content-Encoding") != "" {
			stats.Bypassed.Add(1)
			return nil
		}
		select {
		case slots <- struct{}{}:
		default:
			stats.Bypassed.Add(1)
			stats.CapacityBypassed.Add(1)
			return nil
		}
		resp.Header.Set("Content-Encoding", "gzip")
		resp.Header.Del("Content-Length")
		resp.Header.Del("ETag")
		resp.Header.Del("Content-MD5")
		resp.Header.Del("Digest")
		resp.Header.Set("Cache-Control", "private, no-store, no-cache, no-transform")
		resp.Header.Set("Pragma", "no-cache")
		resp.Header.Add("Vary", "Accept-Encoding")
		resp.ContentLength = -1
		body := wrapGzip(resp.Request.Context(), resp.Body, cfg, stats, limiter)
		resp.Body = &releaseBody{ReadCloser: body, release: func() { <-slots }}
		stats.Wrapped.Add(1)
		return nil
	}

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		meta := requestMeta{
			codingAllowed: allowsGzip(r.Header.Get("Accept-Encoding")),
			downlink:      isDownlinkRequest(r),
		}
		r = r.WithContext(context.WithValue(r.Context(), metaKey{}, meta))
		proxy.ServeHTTP(w, r)
	})
}

func streamHTTPHandler(proxy http.Handler, stats *streamStats, forceClientGzip bool) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/__gzip_stream_health" {
			if r.Method != http.MethodGet {
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if r.URL.Path == "/__gzip_stream_stats" {
			if r.Method != http.MethodGet {
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(stats.snapshot())
			return
		}
		if forceClientGzip && isDownlinkRequest(r) {
			r = r.Clone(r.Context())
			r.Header.Del("Accept-Encoding")
		}
		proxy.ServeHTTP(w, r)
	})
}

func validateLoopbackAddr(addr string) error {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return err
	}
	pn, err := strconv.Atoi(port)
	if err != nil {
		return err
	}
	if host != "127.0.0.1" || pn < 1024 || pn > 65535 {
		return fmt.Errorf("address %q must be 127.0.0.1:<1024..65535>", addr)
	}
	return nil
}

func main() {
	listen := flag.String("listen", "127.0.0.1:29145", "loopback listener address")
	backend := flag.String("backend", "127.0.0.1:9001", "loopback XHTTP backend address")
	forceClientGzip := flag.Bool("force-client-gzip", false, "force gzip coding on verified downlink paths")
	ttl := flag.Duration("ttl", 0, "optional lifetime; zero disables expiry")
	cfg := defaultConfig()
	flag.DurationVar(&cfg.Interval, "interval", cfg.Interval, "quiet interval before finite filler burst")
	flag.IntVar(&cfg.BurstBytes, "burst-bytes", cfg.BurstBytes, "empty DEFLATE bytes per burst, multiple of 5")
	flag.IntVar(&cfg.BurstsPerEpoch, "bursts", cfg.BurstsPerEpoch, "maximum filler pulses after real data; 0 or 1")
	flag.Int64Var(&cfg.GlobalRate, "global-filler-rate", cfg.GlobalRate, "global filler token refill, bytes/second")
	flag.Int64Var(&cfg.GlobalBurst, "global-filler-burst", cfg.GlobalBurst, "global filler bucket capacity, bytes")
	flag.Int64Var(&cfg.StreamRate, "stream-filler-rate", cfg.StreamRate, "per-stream filler token refill, bytes/second")
	flag.Int64Var(&cfg.StreamBurst, "stream-filler-burst", cfg.StreamBurst, "per-stream filler bucket capacity, bytes")
	flag.IntVar(&cfg.MaxDownlinks, "max-downlinks", cfg.MaxDownlinks, "max simultaneous wrapped downlinks (1..128)")
	flag.Parse()

	if err := validateLoopbackAddr(*listen); err != nil {
		log.Fatalf("invalid -listen: %v", err)
	}
	if err := validateLoopbackAddr(*backend); err != nil {
		log.Fatalf("invalid -backend: %v", err)
	}
	if *ttl < 0 ||
		cfg.Interval < 10*time.Millisecond ||
		cfg.BurstBytes < 5 || cfg.BurstBytes > 65535 || cfg.BurstBytes%5 != 0 ||
		cfg.BurstsPerEpoch < 0 || cfg.BurstsPerEpoch > 1 ||
		cfg.MaxDownlinks < 1 || cfg.MaxDownlinks > 128 ||
		cfg.GlobalRate <= 0 || cfg.StreamRate <= 0 ||
		cfg.GlobalBurst < int64(cfg.BurstBytes) || cfg.StreamBurst < int64(cfg.BurstBytes) {
		log.Fatal("invalid stream-proxy parameters")
	}

	stats := &streamStats{}
	target := &url.URL{Scheme: "http", Host: *backend}
	proxy := newStreamProxy(target, cfg, stats)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	cancel := func() {}
	if *ttl > 0 {
		ctx, cancel = context.WithTimeout(ctx, *ttl)
	}
	defer cancel()

	server := &http.Server{
		Addr:              *listen,
		Handler:           streamHTTPHandler(proxy, stats, *forceClientGzip),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       15 * time.Second,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}

	shutdownDone := make(chan struct{})
	go func() {
		defer close(shutdownDone)
		<-ctx.Done()
		shutdownCtx, c := context.WithTimeout(context.Background(), 2*time.Second)
		defer c()
		_ = server.Shutdown(shutdownCtx)
		_ = server.Close()
	}()

	if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		fmt.Fprintln(os.Stderr, "stream listener:", err)
		os.Exit(1)
	}
	<-shutdownDone
	b, _ := json.Marshal(stats.snapshot())
	fmt.Fprintln(os.Stderr, string(b))
}
