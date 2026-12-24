// Command egress is LiteLLM's only way in and out.
//
// LiteLLM sits on networks without a route to anywhere. For its requests to
// the model providers it uses this program as its HTTP proxy, which connects
// only to the hosts listed in a file. In the other direction it passes the
// published port on to LiteLLM, because Docker can't publish a port of a
// container that has internal networks only.
//
//	egress [-allow FILE] [-listen :3128] [-forward :4000=litellm:4000]
//	egress -check    exit 0 if the proxy on this machine answers
//
// Checking the name in a CONNECT request is not enough: many sites share the
// addresses of api.openai.com or raw.githubusercontent.com, and the server
// picks one by the name inside the TLS handshake. So that name has to be the
// same one. Nothing is decrypted.
package main

import (
	"bufio"
	"bytes"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"os/signal"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

const (
	dialTimeout  = 15 * time.Second
	helloTimeout = 10 * time.Second
	extensionECH = 0xfe0d // encrypted_client_hello: hides the real name
)

// allowlist holds "host:port" entries: tunnels for TLS, plain for http://.
type allowlist struct{ tunnel, plain map[string]bool }

var validHost = regexp.MustCompile(`^(\*\.)?[a-z0-9]([a-z0-9._-]*[a-z0-9])?$`)

// parseAllowlist refuses the whole file for one bad line, so that a typing
// mistake is noticed at the start and not as a failing provider.
func parseAllowlist(r io.Reader) (*allowlist, error) {
	list := &allowlist{map[string]bool{}, map[string]bool{}}
	lines := bufio.NewScanner(r)
	for n := 1; lines.Scan(); n++ {
		text, _, _ := strings.Cut(lines.Text(), "#")
		entry := strings.ToLower(strings.TrimSpace(text))
		if entry == "" {
			continue
		}
		into, port := list.tunnel, "443"
		host, isPlain := strings.CutPrefix(entry, "http://")
		if isPlain {
			into, port = list.plain, "80"
		}
		if h, p, err := net.SplitHostPort(host); err == nil {
			host, port = h, p
		}
		number, err := net.LookupPort("tcp", port)
		if err != nil || number == 0 || !validHost.MatchString(host) {
			return nil, fmt.Errorf("line %d: %q is not a host, host:port or http://host:port", n, entry)
		}
		into[net.JoinHostPort(host, fmt.Sprint(number))] = true
	}
	if err := lines.Err(); err != nil {
		return nil, err
	}
	if len(list.tunnel)+len(list.plain) == 0 {
		return nil, errors.New("it lists no hosts")
	}
	return list, nil
}

// has reports whether host:port is listed, itself or as part of *.domain.
func has(entries map[string]bool, host, port string) bool {
	host = strings.ToLower(host)
	if entries[net.JoinHostPort(host, port)] {
		return true
	}
	if net.ParseIP(host) != nil {
		return false
	}
	for {
		_, parent, found := strings.Cut(host, ".")
		if !found {
			return false
		}
		if entries[net.JoinHostPort("*."+parent, port)] {
			return true
		}
		host = parent
	}
}

type proxy struct {
	allow *allowlist
	plain *httputil.ReverseProxy
}

func newProxy(allow *allowlist) *proxy {
	return &proxy{allow, &httputil.ReverseProxy{
		// The request already names its target. ReverseProxy would drop odd
		// parts of the query.
		Rewrite:       func(r *httputil.ProxyRequest) { r.Out.URL.RawQuery = r.In.URL.RawQuery },
		FlushInterval: -1, // pass on streamed answers at once
		Transport: &http.Transport{ // no Proxy: never through another one
			DialContext:     (&net.Dialer{Timeout: dialTimeout}).DialContext,
			IdleConnTimeout: 90 * time.Second,
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			log.Printf("failed http://%s: %v", r.URL.Host, err)
			http.Error(w, "egress: cannot reach "+r.URL.Host, http.StatusBadGateway)
		},
	}}
}

func (p *proxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.Method == http.MethodConnect:
		p.connect(w, r)
	case r.URL.Scheme == "http" && r.URL.Host != "":
		port := r.URL.Port()
		if port == "" {
			port = "80"
		}
		if !has(p.allow.plain, r.URL.Hostname(), port) {
			deny(w, "http://"+r.URL.Host)
			return
		}
		p.plain.ServeHTTP(w, r)
	case r.URL.Path == "/healthz":
		fmt.Fprintln(w, "ok")
	default:
		http.Error(w, "egress: this is a proxy", http.StatusBadRequest)
	}
}

func deny(w http.ResponseWriter, target string) {
	log.Printf("denied %q: not in the allowlist", target)
	http.Error(w, "egress: "+target+" is not in the allowlist", http.StatusForbidden)
}

func (p *proxy) connect(w http.ResponseWriter, r *http.Request) {
	host, port, err := net.SplitHostPort(r.Host)
	if err != nil || !has(p.allow.tunnel, host, port) {
		deny(w, r.Host)
		return
	}
	server, err := net.DialTimeout("tcp", r.Host, dialTimeout)
	if err != nil {
		log.Printf("failed %s: %v", r.Host, err)
		http.Error(w, "egress: cannot reach "+r.Host, http.StatusBadGateway)
		return
	}
	defer server.Close()
	client, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		log.Printf("failed %s: %v", r.Host, err)
		return
	}
	defer client.Close()
	client.SetDeadline(time.Time{})
	if _, err := io.WriteString(client, "HTTP/1.1 200 Connection established\r\n\r\n"); err != nil {
		return
	}
	var start []byte
	if net.ParseIP(host) == nil { // an address has no name to compare
		client.SetReadDeadline(time.Now().Add(helloTimeout))
		if start, err = checkHello(buffered.Reader, host); err != nil {
			log.Printf("denied %s: %v", r.Host, err)
			return
		}
		client.SetReadDeadline(time.Time{})
	}
	join(client, io.MultiReader(bytes.NewReader(start), buffered.Reader), server)
}

// checkHello reads the first TLS message, which must ask for host, and
// returns the bytes it read.
func checkHello(r io.Reader, host string) ([]byte, error) {
	var read bytes.Buffer
	var hello *tls.ClientHelloInfo
	seen := errors.New("seen")
	err := tls.Server(helloConn{Reader: io.TeeReader(r, &read)}, &tls.Config{
		GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
			hello = h
			return nil, seen
		},
	}).Handshake()
	switch {
	case hello == nil:
		return nil, fmt.Errorf("no TLS handshake: %w", err)
	case !strings.EqualFold(hello.ServerName, host):
		return nil, fmt.Errorf("the TLS handshake asks for %q", hello.ServerName)
	case slices.Contains(hello.Extensions, extensionECH):
		return nil, errors.New("the TLS handshake hides a name (ECH)")
	}
	return read.Bytes(), nil
}

// helloConn lets crypto/tls read a handshake, and drops what it would answer.
type helloConn struct {
	net.Conn // nil: anything else is a bug
	io.Reader
}

func (c helloConn) Read(b []byte) (int, error)     { return c.Reader.Read(b) }
func (helloConn) Write(b []byte) (int, error)      { return len(b), nil }
func (helloConn) SetWriteDeadline(time.Time) error { return nil }
func (helloConn) Close() error                     { return nil }

// join copies both ways until both sides are done. fromClient is client,
// with what was already read from it in front.
func join(client net.Conn, fromClient io.Reader, server net.Conn) {
	done := make(chan struct{})
	go func() {
		pipe(server, fromClient, client)
		close(done)
	}()
	pipe(client, server, server)
	<-done
}

// pipe copies until the end of the input and passes the end on. After an
// error it closes both connections, so that the other direction stops too.
func pipe(to net.Conn, from io.Reader, source net.Conn) {
	_, err := io.Copy(to, from)
	if err == nil {
		if half, ok := to.(interface{ CloseWrite() error }); ok {
			err = half.CloseWrite()
		}
	}
	if err != nil {
		to.Close()
		source.Close()
	}
}

func forward(listener net.Listener, target string) error {
	for {
		client, err := listener.Accept()
		if err != nil {
			return err
		}
		go func() {
			defer client.Close()
			server, err := net.DialTimeout("tcp", target, dialTimeout)
			if err != nil {
				log.Printf("failed %s: %v", target, err)
				return
			}
			defer server.Close()
			join(client, client, server)
		}()
	}
}

func check(listen string) error {
	_, port, err := net.SplitHostPort(listen)
	if err != nil {
		return err
	}
	client := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{}}
	answer, err := client.Get("http://127.0.0.1:" + port + "/healthz")
	if err != nil {
		return err
	}
	defer answer.Body.Close()
	if answer.StatusCode != http.StatusOK {
		return errors.New(answer.Status)
	}
	return nil
}

func main() {
	log.SetFlags(log.LstdFlags | log.LUTC)
	allowFile := flag.String("allow", "/etc/egress/allow.txt", "file with the allowed hosts")
	listen := flag.String("listen", ":3128", "address of the proxy")
	forwards := flag.String("forward", "", "LISTEN=TARGET: pass connections on")
	checking := flag.Bool("check", false, "test the running proxy")
	flag.Parse()
	if *checking {
		if err := check(*listen); err != nil {
			log.Fatal(err)
		}
		return
	}

	file, err := os.Open(*allowFile)
	if err != nil {
		log.Fatal(err)
	}
	allow, err := parseAllowlist(file)
	file.Close()
	if err != nil {
		log.Fatalf("%s: %v", *allowFile, err)
	}
	if *forwards != "" {
		from, target, found := strings.Cut(*forwards, "=")
		if !found {
			log.Fatal("-forward takes LISTEN=TARGET")
		}
		listener, err := net.Listen("tcp", from)
		if err != nil {
			log.Fatal(err)
		}
		go func() { log.Fatal(forward(listener, target)) }()
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	go func() { <-stop; os.Exit(0) }()

	log.Printf("%d hosts allowed", len(allow.tunnel)+len(allow.plain))
	server := &http.Server{Addr: *listen, Handler: newProxy(allow), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 2 * time.Minute}
	log.Fatal(server.ListenAndServe())
}
