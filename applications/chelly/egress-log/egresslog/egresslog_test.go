package egresslog

import (
	"bytes"
	"crypto/tls"
	"encoding/json"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/miekg/dns"
)

type fakeConn struct {
	net.Conn
	remote  net.Addr
	written bytes.Buffer
	closed  bool
}

func (c *fakeConn) Write(b []byte) (int, error) { return c.written.Write(b) }
func (c *fakeConn) Close() error                { c.closed = true; return nil }
func (c *fakeConn) RemoteAddr() net.Addr        { return c.remote }

var started = time.Date(2026, 11, 29, 0, 0, 0, 0, time.UTC)

func newTestSink() (*Sink, *bytes.Buffer) {
	var out bytes.Buffer
	return &Sink{
		open: func() (io.Writer, error) { return &out, nil },
		now:  func() time.Time { return started },
	}, &out
}

func records(t *testing.T, out *bytes.Buffer) []Record {
	t.Helper()
	var rs []Record
	for _, line := range strings.Split(strings.TrimSpace(out.String()), "\n") {
		if line == "" {
			continue
		}
		var r Record
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			t.Fatalf("%q: %v", line, err)
		}
		rs = append(rs, r)
	}
	return rs
}

func clientHello(t *testing.T, serverName string) []byte {
	t.Helper()
	client, server := net.Pipe()
	go func() {
		_ = tls.Client(client, &tls.Config{ServerName: serverName, InsecureSkipVerify: true}).Handshake()
	}()
	buf := make([]byte, 64<<10)
	var hello []byte
	_ = server.SetReadDeadline(time.Now().Add(time.Second))
	for {
		n, err := server.Read(buf)
		hello = append(hello, buf[:n]...)
		if _, state := parseSNI(hello); state != helloIncomplete || err != nil {
			break
		}
	}
	server.Close()
	client.Close()
	return hello
}

var tcpDst = &net.TCPAddr{IP: net.ParseIP("203.0.113.1"), Port: 443}

func TestTCPRecordsSNIWithoutChangingTheBytes(t *testing.T) {
	sink, out := newTestSink()
	outbound := &fakeConn{remote: tcpDst}
	hello := clientHello(t, "api.example.com")

	c := sink.tcp(outbound)
	for i := range hello {
		if _, err := c.Write(hello[i : i+1]); err != nil {
			t.Fatal(err)
		}
	}
	_, _ = c.Write([]byte("rest"))
	_ = c.Close()

	if !bytes.Equal(outbound.written.Bytes(), append(hello, "rest"...)) {
		t.Fatal("outbound bytes differ from what the guest wrote")
	}
	want := []Record{{Time: started, Proto: "tcp", Dst: "203.0.113.1:443", SNI: "api.example.com"}}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestTCPRecordsDestinationOfNonTLS(t *testing.T) {
	sink, out := newTestSink()
	c := sink.tcp(&fakeConn{remote: tcpDst})

	_, _ = c.Write([]byte("GET / HTTP/1.1\r\n"))
	_, _ = c.Write([]byte("Host: example.com\r\n\r\n"))
	_ = c.Close()

	want := []Record{{Time: started, Proto: "tcp", Dst: "203.0.113.1:443"}}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestTCPRecordsOnCloseWhenTheGuestNeverWrites(t *testing.T) {
	sink, out := newTestSink()
	c := sink.tcp(&fakeConn{remote: tcpDst})

	_ = c.(closeWriter).CloseWrite()
	_ = c.Close()

	want := []Record{{Time: started, Proto: "tcp", Dst: "203.0.113.1:443"}}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestTCPGivesUpOnAnOversizedHello(t *testing.T) {
	sink, out := newTestSink()
	c := sink.tcp(&fakeConn{remote: tcpDst})

	_, _ = c.Write([]byte{recordTypeHandshake, 3, 1, 0xff, 0xff})
	_, _ = c.Write(make([]byte, maxClientHello))
	if got := records(t, out); len(got) != 1 || got[0].SNI != "" {
		t.Fatalf("got %+v, want one record without SNI", got)
	}
}

func dnsQuery(t *testing.T, name string, qtype uint16) []byte {
	t.Helper()
	m := new(dns.Msg)
	m.SetQuestion(name, qtype)
	b, err := m.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestUDPRecordsEveryQueryToPort53(t *testing.T) {
	sink, out := newTestSink()
	dst := &net.UDPAddr{IP: net.ParseIP("8.8.8.8"), Port: 53}
	c := sink.udp(&fakeConn{remote: dst})

	_, _ = c.Write(dnsQuery(t, "a.example.com.", dns.TypeA))
	_, _ = c.Write(dnsQuery(t, "b.example.com.", dns.TypeAAAA))

	want := []Record{
		{Time: started, Proto: "udp", Dst: "8.8.8.8:53", Name: "a.example.com.", Type: "A"},
		{Time: started, Proto: "udp", Dst: "8.8.8.8:53", Name: "b.example.com.", Type: "AAAA"},
	}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestUDPRecordsAFlowOnce(t *testing.T) {
	sink, out := newTestSink()
	dst := &net.UDPAddr{IP: net.ParseIP("203.0.113.1"), Port: 443}
	c := sink.udp(&fakeConn{remote: dst})

	_, _ = c.Write([]byte("quic 1"))
	_, _ = c.Write([]byte("quic 2"))

	want := []Record{{Time: started, Proto: "udp", Dst: "203.0.113.1:443"}}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestDNSRecordsQuestionsWithAnswers(t *testing.T) {
	sink, out := newTestSink()
	a, _ := dns.NewRR("api.example.com. 60 IN A 203.0.113.1")
	cname, _ := dns.NewRR("www.example.com. 60 IN CNAME api.example.com.")

	sink.dns([]dns.Question{{Name: "www.example.com.", Qtype: dns.TypeA}}, []dns.RR{cname, a})

	want := []Record{{Time: started, Proto: "dns", Name: "www.example.com.", Type: "A", Answers: []string{"api.example.com.", "203.0.113.1"}}}
	if got := records(t, out); !equalRecords(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestNothingIsWrittenWithoutAPath(t *testing.T) {
	s := &Sink{now: time.Now}
	s.write(Record{Proto: "icmp"})
	if s.w != nil {
		t.Fatal("a sink without a path opened a writer")
	}
}

func equalRecords(a, b []Record) bool {
	x, _ := json.Marshal(a)
	y, _ := json.Marshal(b)
	return bytes.Equal(x, y)
}
