package main

import (
	"bufio"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestProxyLoopback(t *testing.T) {
	ln, err := listenProxy()
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if !ln.Addr().(*net.TCPAddr).IP.IsLoopback() {
		t.Fatal("proxy exposed on USB")
	}
	c, err := net.DialTimeout("tcp4", ln.Addr().String(), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
}

func TestProxyFailureKeepsControlSession(t *testing.T) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_SEQPACKET, 0)
	if err != nil {
		t.Fatal(err)
	}
	ui := os.NewFile(uintptr(fds[0]), "service")
	wizard := os.NewFile(uintptr(fds[1]), "wizard")
	defer ui.Close()
	defer wizard.Close()
	s, _, err := newService(ui)
	if err != nil {
		t.Fatal(err)
	}
	attempt := 0
	s.openProxy = func() (net.Listener, error) {
		attempt++
		if attempt == 1 {
			return nil, errors.New("injected proxy failure")
		}
		return listenProxy()
	}
	client, server := net.Pipe()
	defer client.Close()
	go s.handle(server)
	client.SetDeadline(time.Now().Add(5 * time.Second))
	if banner, err := bufio.NewReader(client).ReadString('\n'); err != nil || banner != "Peacock-OOBE/1\n" {
		t.Fatal(err)
	}
	c := tls.Client(client, &tls.Config{InsecureSkipVerify: true}) // private net.Pipe
	enc, dec := json.NewEncoder(c), json.NewDecoder(c)
	exchange := func(q request, prefix string) {
		t.Helper()
		if err := enc.Encode(q); err != nil {
			t.Fatal(err)
		}
		var frame map[string]any
		if err := dec.Decode(&frame); err != nil {
			t.Fatal(err)
		}
		var msg [256]byte
		n, err := wizard.Read(msg[:])
		if err != nil || !strings.HasPrefix(string(msg[:n]), prefix) {
			t.Fatal("missing wizard notification", prefix, err)
		}
	}
	exchange(request{PIN: s.pin}, "paired")
	exchange(request{Action: "internet", Revision: 7}, "proxy-error 7")
	exchange(request{Action: "internet", Revision: 7}, "internet 7 ")
}
