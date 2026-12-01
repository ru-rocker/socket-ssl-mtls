// service-a: keeps one mTLS connection to host-b and sends a line every few seconds.
// It reconnects, with a freshly loaded certificate, at half of the certificate's remaining life.
package main

import (
	"bufio"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"time"
)

var (
	addr     = flag.String("addr", "host-b:9443", "server address")
	certFile = flag.String("cert", "/etc/mtls/client.pem", "combined key+cert+chain PEM; empty sends no certificate")
	caFile   = flag.String("ca", "/etc/mtls/ca-chain.pem", "CA chain used to verify the server")
	interval = flag.Duration("interval", 5*time.Second, "time between messages")
	once     = flag.Bool("once", false, "send one message and exit (tests)")
	hold     = flag.Bool("hold", false, "never reconnect; exit on the first error (tests)")
)

// dial returns a connection and the expiry of the certificate it presented.
func dial() (*tls.Conn, time.Time, error) {
	var expiry time.Time
	ca, err := os.ReadFile(*caFile)
	if err != nil {
		return nil, expiry, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, expiry, fmt.Errorf("no certificates in %s", *caFile)
	}
	cfg := &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}
	if *certFile != "" {
		cert, err := tls.LoadX509KeyPair(*certFile, *certFile)
		if err != nil {
			return nil, expiry, err
		}
		expiry = cert.Leaf.NotAfter
		// Always send it. With Config.Certificates, Go silently omits a certificate whose
		// issuer the server did not list, which would hide the server's own check.
		cfg.GetClientCertificate = func(*tls.CertificateRequestInfo) (*tls.Certificate, error) { return &cert, nil }
	}
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 5 * time.Second}, "tcp", *addr, cfg)
	return conn, expiry, err
}

// session runs one connection. It returns nil when it is time to rotate.
func session(onReply func()) error {
	conn, expiry, err := dial()
	if err != nil {
		return err
	}
	defer conn.Close()
	var rotate time.Time
	if !*hold && !expiry.IsZero() {
		rotate = time.Now().Add(max(time.Until(expiry)/2, 5*time.Second))
	}
	id := conn.LocalAddr().String()
	log.Printf("connected conn=%s cert_expires=%s reconnect_at=%s", id, stamp(expiry), stamp(rotate))

	r := bufio.NewReader(conn)
	for seq := 1; ; seq++ {
		conn.SetDeadline(time.Now().Add(10 * time.Second))
		if _, err := fmt.Fprintf(conn, "msg %d\n", seq); err != nil {
			return err
		}
		reply, err := r.ReadString('\n')
		if err != nil {
			return err
		}
		log.Printf("conn=%s unix=%d reply=%q", id, time.Now().Unix(), reply)
		onReply()
		if *once {
			return nil
		}
		time.Sleep(*interval)
		if !rotate.IsZero() && time.Now().After(rotate) {
			log.Printf("rotating conn=%s", id)
			return nil
		}
	}
}

func stamp(t time.Time) string {
	if t.IsZero() {
		return "never"
	}
	return t.UTC().Format(time.RFC3339)
}

func main() {
	flag.Parse()
	log.SetOutput(os.Stdout)
	backoff := time.Second
	for {
		err := session(func() { backoff = time.Second })
		if *once || *hold {
			if err != nil {
				log.Fatalf("ERROR %v", err)
			}
			return
		}
		if err != nil {
			log.Printf("ERROR %v; retry in %s", err, backoff)
			time.Sleep(backoff)
			backoff = min(backoff*2, 30*time.Second)
		}
	}
}
