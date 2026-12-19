// oobed runs only as a child of the framebuffer wizard. fd 3 is a private
// SOCK_SEQPACKET socket. Only the wizard can issue a prompt or start apply.
package main

import (
	"bufio"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

type service struct {
	ui        *os.File
	config    *tls.Config
	pin       string
	mu        sync.Mutex
	active    bool
	retry     time.Time
	page      json.RawMessage
	pending   map[string]net.Conn
	openProxy func() (net.Listener, error)
}

type request struct {
	PIN      string
	Tunnel   string
	Action   string
	Revision uint64
	Values   []string
	Clock    int64
}

func newService(ui *os.File) (*service, string, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, "", err
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: time.Unix(0, 0), NotAfter: time.Unix(4102444800, 0)}
	der, err := x509.CreateCertificate(rand.Reader, template, template, pub, priv)
	if err != nil {
		return nil, "", err
	}
	n, err := rand.Int(rand.Reader, big.NewInt(1000000))
	if err != nil {
		return nil, "", err
	}
	s := &service{ui: ui, openProxy: listenProxy, pin: fmt.Sprintf("%06d", n), pending: map[string]net.Conn{},
		config: &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}}}}
	sum := sha256.Sum256(der)
	return s, fmt.Sprintf("%X-%s", sum[:6], s.pin), nil
}

// The simulator links a loopback address into its own test binary.
var listenAddress = "172.16.42.1:4242"

func main() {
	ui := os.NewFile(3, "wizard")
	s, code, err := newService(ui)
	if err != nil {
		return
	}
	go func() {
		buf := make([]byte, 65536)
		for {
			n, err := ui.Read(buf)
			if err != nil {
				os.Exit(0)
			}
			if json.Valid(buf[:n]) {
				s.mu.Lock()
				if s.active {
					s.page = append(json.RawMessage(nil), buf[:n]...)
				}
				s.mu.Unlock()
			}
		}
	}()
	// RNDIS may still be enumerating when LVGL starts.
	var ln net.Listener
	for {
		ln, err = net.Listen("tcp4", listenAddress)
		if err == nil {
			break
		}
		time.Sleep(time.Second)
	}
	fmt.Fprintf(ui, "code %s", code)
	slots := make(chan struct{}, 32)
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		peer := c.RemoteAddr().(*net.TCPAddr).IP
		if !strings.HasPrefix(peer.String(), "172.16.42.") && !(ln.Addr().(*net.TCPAddr).IP.IsLoopback() && peer.IsLoopback()) {
			c.Close()
			continue
		}
		select {
		case slots <- struct{}{}:
			go func() { defer func() { <-slots }(); s.handle(c) }()
		default:
			c.Close()
		}
	}
}

// The base runs before the flavor's network manager. A successful bind
// alone doesn't guarantee that a fetcher can reach 127.0.0.1.
func listenProxy() (net.Listener, error) {
	lo, err := net.InterfaceByName("lo")
	if err != nil {
		return nil, err
	}
	if lo.Flags&net.FlagUp == 0 {
		if err := exec.Command("/usr/bin/busybox", "ip", "link", "set", "lo", "up").Run(); err != nil {
			return nil, err
		}
	}
	// A UDP dial checks the local route without sending any traffic or
	// injecting a fake client into the proxy's accept queue.
	route, err := net.Dial("udp4", "127.0.0.1:80")
	if err != nil {
		return nil, err
	}
	route.Close()
	return net.Listen("tcp4", "127.0.0.1:0")
}

func (s *service) handle(raw net.Conn) {
	defer raw.Close()
	raw.SetDeadline(time.Now().Add(6 * time.Second))
	if _, err := io.WriteString(raw, "Peacock-OOBE/1\n"); err != nil {
		return
	}
	c := tls.Server(raw, s.config)
	r := bufio.NewReaderSize(c, 32768)
	read := func(q *request) bool {
		b, err := r.ReadSlice('\n')
		return err == nil && json.Unmarshal(b, q) == nil
	}
	var hello request
	if !read(&hello) {
		return
	}
	s.mu.Lock()
	if hello.Tunnel != "" {
		peer := s.pending[hello.Tunnel]
		delete(s.pending, hello.Tunnel)
		s.mu.Unlock()
		if peer == nil {
			return
		}
		defer peer.Close()
		c.SetDeadline(time.Time{})
		go func() { io.Copy(c, peer); c.Close() }()
		io.Copy(peer, r)
		return
	}
	if s.active || time.Now().Before(s.retry) {
		s.mu.Unlock()
		return
	}
	if hello.PIN != s.pin {
		s.retry = time.Now().Add(2 * time.Second)
		s.mu.Unlock()
		return
	}
	s.active = true
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		for k, v := range s.pending {
			v.Close()
			delete(s.pending, k)
		}
		fmt.Fprint(s.ui, "offline")
		s.active = false
		s.page = nil
	}()
	fmt.Fprint(s.ui, "paired")
	var proxy net.Listener
	defer func() {
		if proxy != nil {
			proxy.Close()
		}
	}()
	enc := json.NewEncoder(c)
	for {
		c.SetDeadline(time.Now().Add(12 * time.Second))
		s.mu.Lock()
		msg := struct {
			Page    json.RawMessage `json:"page"`
			Tunnels []string        `json:"tunnels,omitempty"`
		}{Page: s.page}
		for k := range s.pending {
			msg.Tunnels = append(msg.Tunnels, k)
		}
		s.mu.Unlock()
		if enc.Encode(msg) != nil {
			return
		}
		var q request
		if !read(&q) {
			return
		}
		switch q.Action {
		case "poll":
		case "internet":
			if proxy == nil {
				var err error
				proxy, err = s.openProxy()
				if err != nil {
					fmt.Fprintln(os.Stderr, "oobed: USB proxy:", err)
					fmt.Fprintf(s.ui, "proxy-error %d", q.Revision)
					continue
				}
				go s.forward(proxy)
			}
			fmt.Fprintf(s.ui, "internet %d %d %d", q.Revision, proxy.Addr().(*net.TCPAddr).Port, q.Clock)
		case "next", "back", "finish", "retry":
			if len(q.Values) > 24 {
				return
			}
			data := fmt.Sprintf("%s %d", q.Action, q.Revision)
			for _, v := range q.Values {
				if len(v) > 255 || strings.ContainsAny(v, "\r\n\x00") {
					return
				}
				data += "\x00" + v
			}
			if _, err := s.ui.Write([]byte(data)); err != nil {
				return
			}
		default:
			return
		}
	}
}

// Each local HTTP connection gets a single-use ticket. The desktop dials
// back over pinned TLS, so neither side exposes an HTTP proxy on the LAN.
func (s *service) forward(ln net.Listener) {
	for {
		peer, err := ln.Accept()
		if err != nil {
			return
		}
		var nonce [16]byte
		if _, err = rand.Read(nonce[:]); err != nil {
			peer.Close()
			return
		}
		id := hex.EncodeToString(nonce[:])
		s.mu.Lock()
		if len(s.pending) >= 16 || !s.active {
			s.mu.Unlock()
			peer.Close()
			continue
		}
		s.pending[id] = peer
		s.mu.Unlock()
		time.AfterFunc(8*time.Second, func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			if p := s.pending[id]; p != nil {
				delete(s.pending, id)
				p.Close()
			}
		})
	}
}
