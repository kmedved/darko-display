// darko-display (MIT).

// Package localturn runs a pion/turn server on 127.0.0.1 over UDP, TCP and TLS (self-signed), for
// the Go relay tests and for cmd/turnd, which the Swift DarkoRelayTests start as a process.
package localturn

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/pion/logging"
	"github.com/pion/turn/v5"
)

// Options configures Start. Zero values pick the defaults.
type Options struct {
	Username string // default "darko"
	Password string // default "darko-test-credential"
	Realm    string // default "darko.test"
	UDPPort  int    // 0 = ephemeral
	TCPPort  int
	TLSPort  int
	// CertDir receives cert.pem and key.pem. Empty: a new temporary directory, removed by Close.
	CertDir string
}

// Server is a running local TURN server.
type Server struct {
	Host     string `json:"host"`
	UDPPort  int    `json:"udp"`
	TCPPort  int    `json:"tcp"`
	TLSPort  int    `json:"tls"`
	Username string `json:"username"`
	Password string `json:"credential"`
	Realm    string `json:"realm"`
	CertFile string `json:"cert"`
	KeyFile  string `json:"key"`

	turn      *turn.Server
	removeDir string
}

// Start listens on 127.0.0.1 and serves TURN over UDP, TCP and TLS.
func Start(opts Options) (*Server, error) {
	s := &Server{
		Host:     "127.0.0.1",
		Username: orString(opts.Username, "darko"),
		Password: orString(opts.Password, "darko-test-credential"),
		Realm:    orString(opts.Realm, "darko.test"),
	}

	dir := opts.CertDir
	if dir == "" {
		tmp, err := os.MkdirTemp("", "darko-turnd-")
		if err != nil {
			return nil, err
		}
		dir, s.removeDir = tmp, tmp
	}
	cert, err := writeSelfSignedCert(dir)
	if err != nil {
		s.cleanup()
		return nil, err
	}
	s.CertFile, s.KeyFile = filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem")

	udp, err := net.ListenPacket("udp4", hostPort(s.Host, opts.UDPPort))
	if err != nil {
		s.cleanup()
		return nil, err
	}
	tcp, err := net.Listen("tcp4", hostPort(s.Host, opts.TCPPort))
	if err != nil {
		_ = udp.Close()
		s.cleanup()
		return nil, err
	}
	tlsListener, err := tls.Listen("tcp4", hostPort(s.Host, opts.TLSPort), &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{cert},
	})
	if err != nil {
		_ = udp.Close()
		_ = tcp.Close()
		s.cleanup()
		return nil, err
	}
	s.UDPPort = udp.LocalAddr().(*net.UDPAddr).Port    //nolint:forcetypeassert
	s.TCPPort = tcp.Addr().(*net.TCPAddr).Port         //nolint:forcetypeassert
	s.TLSPort = tlsListener.Addr().(*net.TCPAddr).Port //nolint:forcetypeassert

	relay := func() turn.RelayAddressGenerator {
		return &turn.RelayAddressGeneratorStatic{RelayAddress: net.ParseIP(s.Host), Address: s.Host}
	}
	key := turn.GenerateAuthKey(s.Username, s.Realm, s.Password)
	// Quiet by default: a test agent closing its TURN/TLS connection makes the server log a
	// harmless closeNotify error. PION_LOG_* scopes (e.g. PION_LOG_DEBUG=turn) still apply.
	loggerFactory := logging.NewDefaultLoggerFactory()
	if loggerFactory.DefaultLogLevel == logging.LogLevelError {
		loggerFactory.DefaultLogLevel = logging.LogLevelDisabled
	}
	server, err := turn.NewServer(turn.ServerConfig{
		Realm:         s.Realm,
		LoggerFactory: loggerFactory,
		AuthHandler: func(ra *turn.RequestAttributes) (string, []byte, bool) {
			if ra.Username != s.Username {
				return "", nil, false
			}
			return ra.Username, key, true
		},
		PacketConnConfigs: []turn.PacketConnConfig{{PacketConn: udp, RelayAddressGenerator: relay()}},
		ListenerConfigs: []turn.ListenerConfig{
			{Listener: tcp, RelayAddressGenerator: relay()},
			{Listener: tlsListener, RelayAddressGenerator: relay()},
		},
	})
	if err != nil {
		_ = udp.Close()
		_ = tcp.Close()
		_ = tlsListener.Close()
		s.cleanup()
		return nil, err
	}
	s.turn = server
	return s, nil
}

// Close stops the server and removes a temporary certificate directory.
func (s *Server) Close() error {
	err := s.turn.Close()
	s.cleanup()
	return err
}

func (s *Server) cleanup() {
	if s.removeDir != "" {
		_ = os.RemoveAll(s.removeDir)
	}
}

// URL is the turn:/turns: URL for one transport: "udp", "tcp" or "tls".
func (s *Server) URL(transport string) (string, error) {
	switch transport {
	case "udp":
		return fmt.Sprintf("turn:%s:%d?transport=udp", s.Host, s.UDPPort), nil
	case "tcp":
		return fmt.Sprintf("turn:%s:%d?transport=tcp", s.Host, s.TCPPort), nil
	case "tls":
		return fmt.Sprintf("turns:%s:%d?transport=tcp", s.Host, s.TLSPort), nil
	default:
		return "", errors.New("localturn: transport must be udp, tcp or tls")
	}
}

// ICEServersJSON is the Worker-shaped ice_servers_json for one transport.
func (s *Server) ICEServersJSON(transport string) (string, error) {
	url, err := s.URL(transport)
	if err != nil {
		return "", err
	}
	data, err := json.Marshal([]map[string]any{{
		"urls": []string{url}, "username": s.Username, "credential": s.Password,
	}})
	return string(data), err
}

func writeSelfSignedCert(dir string) (tls.Certificate, error) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 62))
	if err != nil {
		return tls.Certificate{}, err
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: "darko-turnd"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(7 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              []string{"localhost"},
		IPAddresses:           []net.IP{net.IPv4(127, 0, 0, 1), net.IPv6loopback},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &priv.PublicKey, priv)
	if err != nil {
		return tls.Certificate{}, err
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		return tls.Certificate{}, err
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})
	if err := os.WriteFile(filepath.Join(dir, "cert.pem"), certPEM, 0o600); err != nil {
		return tls.Certificate{}, err
	}
	if err := os.WriteFile(filepath.Join(dir, "key.pem"), keyPEM, 0o600); err != nil {
		return tls.Certificate{}, err
	}
	return tls.X509KeyPair(certPEM, keyPEM)
}

func hostPort(host string, port int) string { return net.JoinHostPort(host, strconv.Itoa(port)) }

func orString(v, def string) string {
	if v == "" {
		return def
	}
	return v
}
