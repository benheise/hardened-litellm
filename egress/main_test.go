package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func list(t *testing.T, lines ...string) *allowlist {
	t.Helper()
	l, err := parseAllowlist(strings.NewReader(strings.Join(lines, "\n")))
	if err != nil {
		t.Fatal(err)
	}
	return l
}

func TestAllowlist(t *testing.T) {
	l := list(t, "# providers", "", "API.example.com  # comment", "*.azure.example", "10.0.0.5:8443", "http://10.0.0.6:11434", "http://nas.lan")
	for _, c := range []struct {
		plain      bool
		host, port string
		want       bool
	}{
		{false, "api.example.com", "443", true},
		{false, "Api.Example.Com", "443", true},
		{false, "api.example.com", "80", false},
		{false, "api.example.com", "22", false},
		{false, "x.api.example.com", "443", false},
		{false, "example.com", "443", false},
		{false, "evilapi.example.com", "443", false},
		{false, "api.example.com.evil.com", "443", false},
		{false, "a.azure.example", "443", true},
		{false, "a.b.azure.example", "443", true},
		{false, "azure.example", "443", false},
		{false, "evilazure.example", "443", false},
		{false, "10.0.0.5", "8443", true},
		{false, "10.0.0.5", "443", false},
		{false, "10.0.0.6", "11434", false},
		{true, "10.0.0.6", "11434", true},
		{true, "nas.lan", "80", true},
		{true, "api.example.com", "443", false},
	} {
		entries := l.tunnel
		if c.plain {
			entries = l.plain
		}
		if got := has(entries, c.host, c.port); got != c.want {
			t.Errorf("%+v: got %v", c, got)
		}
	}
	for _, bad := range []string{"", "# nothing", "https://api.example.com", "api.example.com/v1", "*", "*.", "a b", "host:0", "host:99999", "ho*st.com"} {
		if _, err := parseAllowlist(strings.NewReader(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

// site is a TLS server that answers to example.com, and a proxy in front.
func site(t *testing.T, allowed string) (port string, via *url.URL, roots *x509.CertPool) {
	t.Helper()
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		fmt.Fprintf(w, "hello %d", len(body))
	}))
	t.Cleanup(server.Close)
	_, port, _ = net.SplitHostPort(server.Listener.Addr().String())
	p := httptest.NewServer(newProxy(list(t, fmt.Sprintf(allowed, port))))
	t.Cleanup(p.Close)
	via, _ = url.Parse(p.URL)
	roots = x509.NewCertPool()
	roots.AddCert(server.Certificate())
	return port, via, roots
}

func TestTunnel(t *testing.T) {
	port, via, roots := site(t, "localhost:%s")
	get := func(host, sni string) (string, error) {
		client := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
			Proxy: http.ProxyURL(via), DisableKeepAlives: true,
			// The certificate is for example.com; the name asked for is what counts here.
			TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: sni, InsecureSkipVerify: true},
		}}
		answer, err := client.Post("https://"+host+":"+port, "text/plain", strings.NewReader(strings.Repeat("x", 1<<20)))
		if err != nil {
			return "", err
		}
		defer answer.Body.Close()
		body, err := io.ReadAll(answer.Body)
		return string(body), err
	}
	if got, err := get("localhost", "localhost"); err != nil || got != "hello 1048576" {
		t.Errorf("allowed host: %q, %v", got, err)
	}
	if _, err := get("127.0.0.1", "localhost"); err == nil || !strings.Contains(err.Error(), "Forbidden") {
		t.Errorf("the address of an allowed host: %v", err)
	}
	if got, err := get("localhost", "evil.example"); err == nil {
		t.Errorf("another name in the handshake got through: %q", got)
	}
}

func dialThrough(t *testing.T, via *url.URL, target string) (net.Conn, *bufio.Reader) {
	t.Helper()
	conn, err := net.Dial("tcp", via.Host)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target)
	r := bufio.NewReader(conn)
	answer, err := http.ReadResponse(r, &http.Request{Method: "CONNECT"})
	if err != nil || answer.StatusCode != 200 {
		t.Fatalf("CONNECT %s: %v %v", target, answer, err)
	}
	return conn, r
}

func TestTunnelCarriesOnlyTLS(t *testing.T) {
	port, via, _ := site(t, "localhost:%s")
	conn, r := dialThrough(t, via, "localhost:"+port)
	fmt.Fprint(conn, "GET / HTTP/1.1\r\nHost: evil.example\r\n\r\n")
	if got, _ := io.ReadAll(r); len(got) != 0 {
		t.Errorf("plain text got an answer: %q", got)
	}
}

func TestHiddenNameIsRefused(t *testing.T) {
	// A client that uses ECH shows an allowed name and asks for something else.
	const name = "api.example.com"
	key := []byte{0x00, 0x20}
	key = append(key, make([]byte, 31)...)
	key = append(key, 9) // X25519 base point: a valid public key
	config := []byte{1, 0x00, 0x20}
	config = append(config, key...)
	config = append(config, 0, 4, 0, 1, 0, 1, 0, byte(len(name)))
	config = append(config, name...)
	config = append(config, 0, 0)
	entry := append([]byte{0xfe, 0x0d, 0, byte(len(config))}, config...)
	echList := append([]byte{0, byte(len(entry))}, entry...)

	client, server := net.Pipe()
	go func() {
		tls.Client(client, &tls.Config{ServerName: "evil.example", MinVersion: tls.VersionTLS13, EncryptedClientHelloConfigList: echList}).Handshake()
	}()
	defer client.Close()
	server.SetDeadline(time.Now().Add(5 * time.Second))
	_, err := checkHello(server, name)
	if err == nil || !strings.Contains(err.Error(), "ECH") {
		t.Errorf("got %v", err)
	}
}

func TestPlainHTTP(t *testing.T) {
	model := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "%s %s first\n", r.URL, r.Host)
		w.(http.Flusher).Flush()
		<-r.Context().Done() // never ends: the client must get the first line anyway
	}))
	defer model.Close()
	p := httptest.NewServer(newProxy(list(t, model.URL)))
	defer p.Close()
	via, _ := url.Parse(p.URL)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	client := http.Client{Transport: &http.Transport{Proxy: func(*http.Request) (*url.URL, error) { return via, nil }}}
	req, _ := http.NewRequestWithContext(ctx, "GET", model.URL+"/v1?a=b;c", nil)
	answer, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	line, _ := bufio.NewReader(answer.Body).ReadString('\n')
	if want := "/v1?a=b;c " + strings.TrimPrefix(model.URL, "http://") + " first\n"; line != want {
		t.Errorf("got %q, want %q", line, want)
	}
	answer.Body.Close()
	req, _ = http.NewRequestWithContext(ctx, "GET", "http://other.example/", nil)
	if answer, err = client.Do(req); err != nil || answer.StatusCode != http.StatusForbidden {
		t.Errorf("a host that is not listed: %v %v", answer, err)
	}
}

func TestForward(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.Copy(w, r.Body) }))
	defer target.Close()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go forward(listener, target.Listener.Addr().String())
	answer, err := http.Post("http://"+listener.Addr().String(), "text/plain", strings.NewReader("ping"))
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := io.ReadAll(answer.Body); string(body) != "ping" {
		t.Errorf("got %q", body)
	}
}
