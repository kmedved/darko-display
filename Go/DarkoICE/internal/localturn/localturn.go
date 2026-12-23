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
	"errors"
	"fmt"
	"math/big"
	"net"
	"time"

	"github.com/pion/logging"
	"github.com/pion/turn/v5"
)

// Server is a running local TURN server.
type Server struct {
	UDPPort, TCPPort, TLSPort int

	turn *turn.Server
}

const (
	host     = "127.0.0.1"
	username = "darko"
	password = "darko-test-credential"
	realm    = "darko.test"
)

// Start listens on ephemeral ports of 127.0.0.1 and serves TURN over UDP, TCP and TLS.
func Start() (*Server, error) {
	cert, err := selfSignedCert()
	if err != nil {
		return nil, err
	}
	udp, err := net.ListenPacket("udp4", host+":0")
	if err != nil {
		return nil, err
	}
	tcp, err := net.Listen("tcp4", host+":0")
	if err != nil {
		_ = udp.Close()
		return nil, err
	}
	tlsListener, err := tls.Listen("tcp4", host+":0", &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{cert},
	})
	if err != nil {
		_ = udp.Close()
		_ = tcp.Close()
		return nil, err
	}

	relay := func() turn.RelayAddressGenerator {
		return &turn.RelayAddressGeneratorStatic{RelayAddress: net.ParseIP(host), Address: host}
	}
	key := turn.GenerateAuthKey(username, realm, password)
	// Quiet by default: a test agent closing its TURN/TLS connection makes the server log a
	// harmless closeNotify error. PION_LOG_* scopes (e.g. PION_LOG_DEBUG=turn) still apply.
	loggerFactory := logging.NewDefaultLoggerFactory()
	if loggerFactory.DefaultLogLevel == logging.LogLevelError {
		loggerFactory.DefaultLogLevel = logging.LogLevelDisabled
	}
	server, err := turn.NewServer(turn.ServerConfig{
		Realm:         realm,
		LoggerFactory: loggerFactory,
		AuthHandler: func(ra *turn.RequestAttributes) (string, []byte, bool) {
			if ra.Username != username {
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
		return nil, err
	}
	return &Server{
		UDPPort: udp.LocalAddr().(*net.UDPAddr).Port,    //nolint:forcetypeassert
		TCPPort: tcp.Addr().(*net.TCPAddr).Port,         //nolint:forcetypeassert
		TLSPort: tlsListener.Addr().(*net.TCPAddr).Port, //nolint:forcetypeassert
		turn:    server,
	}, nil
}

// Close stops the server.
func (s *Server) Close() error { return s.turn.Close() }

// URL is the turn:/turns: URL for one transport: "udp", "tcp" or "tls".
func (s *Server) URL(transport string) (string, error) {
	switch transport {
	case "udp":
		return fmt.Sprintf("turn:%s:%d?transport=udp", host, s.UDPPort), nil
	case "tcp":
		return fmt.Sprintf("turn:%s:%d?transport=tcp", host, s.TCPPort), nil
	case "tls":
		return fmt.Sprintf("turns:%s:%d?transport=tcp", host, s.TLSPort), nil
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
		"urls": []string{url}, "username": username, "credential": password,
	}})
	return string(data), err
}

func selfSignedCert() (tls.Certificate, error) {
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
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: priv}, nil
}
