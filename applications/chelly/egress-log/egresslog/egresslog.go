// Package egresslog は guest から外へ出る通信の宛先を JSON Lines で追記する。
//
// 通信は変えない。TCP は guest の接続から読んだ bytes で ClientHello の SNI を読み、
// UDP の 53 は書き込みごとに DNS の問い合わせの名前を読む。
package egresslog

import (
	"encoding/json"
	"io"
	"net"
	"os"
	"sync"
	"time"

	"github.com/miekg/dns"
	log "github.com/sirupsen/logrus"
)

// path は gvproxy の build の ldflags で埋め込む。go test では空のままにして記録しない。
var path string

// Record は 1 行に書く内容。
type Record struct {
	Time    time.Time `json:"time"`
	Proto   string    `json:"proto"`
	Dst     string    `json:"dst,omitempty"`
	SNI     string    `json:"sni,omitempty"`
	Name    string    `json:"name,omitempty"`
	Type    string    `json:"type,omitempty"`
	Answers []string  `json:"answers,omitempty"`
}

// Sink は記録の書き先。時刻は build の印と突き合わせるので UTC の秒にそろえる。
type Sink struct {
	mu   sync.Mutex
	open func() (io.Writer, error)
	w    io.Writer
	now  func() time.Time
}

var defaultSink = newDefaultSink()

func newDefaultSink() *Sink {
	s := &Sink{now: func() time.Time { return time.Now().UTC().Truncate(time.Second) }}
	if path != "" {
		s.open = func() (io.Writer, error) {
			return os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
		}
	}
	return s
}

func (s *Sink) write(r Record) {
	if s.open == nil {
		return
	}
	line, err := json.Marshal(r)
	if err != nil {
		log.Errorf("egresslog: %v", err)
		return
	}
	line = append(line, '\n')
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.w == nil {
		w, err := s.open()
		if err != nil {
			log.Errorf("egresslog: %v", err)
			return
		}
		s.w = w
	}
	if _, err := s.w.Write(line); err != nil {
		log.Errorf("egresslog: %v", err)
	}
}

// TCP は dst へ dial 済みの guest の接続を包み、閉じるか SNI の判定が付いた時点で 1 行書く。
// 外向きの接続を包まないのは、tcpproxy が *net.TCPConn のときだけ keepalive を設定するため。
func TCP(guest net.Conn, dst net.Addr) net.Conn {
	return defaultSink.tcp(guest, dst)
}

// UDP は外向きの UDP の flow を包み、最初の書き込みで 1 行書く。53 宛ては書き込みごとに
// 問い合わせの名前を書く。
func UDP(outbound net.Conn) net.Conn {
	return defaultSink.udp(outbound)
}

// ICMP は echo request の宛先を 1 行書く。
func ICMP(dst net.IP) {
	defaultSink.write(Record{Time: defaultSink.now(), Proto: "icmp", Dst: dst.String()})
}

// DNS は gateway の resolver が答えた問い合わせを 1 件 1 行で書く。
func DNS(questions []dns.Question, answers []dns.RR) {
	defaultSink.dns(questions, answers)
}

func (s *Sink) dns(questions []dns.Question, answers []dns.RR) {
	now := s.now()
	for _, q := range questions {
		r := Record{Time: now, Proto: "dns", Name: q.Name, Type: dns.TypeToString[q.Qtype]}
		for _, a := range answers {
			switch rr := a.(type) {
			case *dns.A:
				r.Answers = append(r.Answers, rr.A.String())
			case *dns.AAAA:
				r.Answers = append(r.Answers, rr.AAAA.String())
			case *dns.CNAME:
				r.Answers = append(r.Answers, rr.Target)
			}
		}
		s.write(r)
	}
}

type closeReader interface{ CloseRead() error }
type closeWriter interface{ CloseWrite() error }

// maxClientHello を超えても SNI が読めなければ、SNI 無しで書く。
const maxClientHello = 16 << 10

type tcpConn struct {
	net.Conn
	sink    *Sink
	dst     net.Addr
	started time.Time
	mu      sync.Mutex
	done    bool
	buf     []byte
}

func (s *Sink) tcp(guest net.Conn, dst net.Addr) net.Conn {
	return &tcpConn{Conn: guest, sink: s, dst: dst, started: s.now()}
}

func (c *tcpConn) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	c.mu.Lock()
	if !c.done {
		c.buf = append(c.buf, b[:n]...)
		if sni, state := parseSNI(c.buf); state != helloIncomplete || len(c.buf) > maxClientHello || err != nil {
			c.emitLocked(sni)
		}
	}
	c.mu.Unlock()
	return n, err
}

func (c *tcpConn) emitLocked(sni string) {
	c.done = true
	c.buf = nil
	c.sink.write(Record{Time: c.started, Proto: "tcp", Dst: c.dst.String(), SNI: sni})
}

func (c *tcpConn) flush() {
	c.mu.Lock()
	if !c.done {
		c.emitLocked("")
	}
	c.mu.Unlock()
}

func (c *tcpConn) Close() error {
	c.flush()
	return c.Conn.Close()
}

// CloseRead と CloseWrite は tcpproxy の半閉じを保つために委ねる。
func (c *tcpConn) CloseRead() error {
	c.flush()
	if r, ok := c.Conn.(closeReader); ok {
		return r.CloseRead()
	}
	return nil
}

func (c *tcpConn) CloseWrite() error {
	if w, ok := c.Conn.(closeWriter); ok {
		return w.CloseWrite()
	}
	return nil
}

type udpConn struct {
	net.Conn
	sink   *Sink
	isDNS  bool
	logged sync.Once
}

func (s *Sink) udp(outbound net.Conn) net.Conn {
	isDNS := false
	if a, ok := outbound.RemoteAddr().(*net.UDPAddr); ok && a.Port == 53 {
		isDNS = true
	}
	return &udpConn{Conn: outbound, sink: s, isDNS: isDNS}
}

func (c *udpConn) Write(b []byte) (int, error) {
	dst := c.RemoteAddr().String()
	if c.isDNS {
		var m dns.Msg
		if err := m.Unpack(b); err == nil && len(m.Question) > 0 {
			for _, q := range m.Question {
				c.sink.write(Record{Time: c.sink.now(), Proto: "udp", Dst: dst, Name: q.Name, Type: dns.TypeToString[q.Qtype]})
			}
			return c.Conn.Write(b)
		}
	}
	c.logged.Do(func() {
		c.sink.write(Record{Time: c.sink.now(), Proto: "udp", Dst: dst})
	})
	return c.Conn.Write(b)
}
