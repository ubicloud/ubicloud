// A load simulation for Agentic Postgres: databases created by connecting to
// new names, each then running light queries for a while. Arrivals follow
// SIM_BASE new databases a second, raised during SIM_BURSTS, a comma-separated
// list of start:seconds:rate; without SIM_BASE, 20-40 a second as before.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	mrand "math/rand/v2"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
)

var (
	total  = envInt("SIM_TOTAL", 0)
	runFor = time.Duration(envInt("SIM_SECONDS", 600)) * time.Second
	base   = envInt("SIM_BASE", 0)
	bursts = parseBursts(os.Getenv("SIM_BURSTS"))
)

type burst struct{ start, seconds, rate int }

func parseBursts(spec string) []burst {
	var out []burst
	for _, part := range strings.Split(spec, ",") {
		var b burst
		if _, err := fmt.Sscanf(strings.TrimSpace(part), "%d:%d:%d", &b.start, &b.seconds, &b.rate); err == nil {
			out = append(out, b)
		}
	}
	return out
}

// rateAt is how many new databases second t of the run asks for.
func rateAt(t int) int {
	if base == 0 {
		return 20 + mrand.IntN(21)
	}
	for _, b := range bursts {
		if t >= b.start && t < b.start+b.seconds {
			return b.rate
		}
	}
	return base
}

func envInt(key string, fallback int) int {
	var n int
	if _, err := fmt.Sscan(os.Getenv(key), &n); err != nil {
		return fallback
	}
	return n
}

const (
	suffix   = "agentic-pg.labs.ubicloud.app"
	interval = 200 * time.Millisecond // between queries in an active session
)

type stats struct {
	mu        sync.Mutex
	connects  []time.Duration
	firsts    []time.Duration
	queries   []time.Duration
	errors    map[string]int
	connected int
}

func (s *stats) add(kind string, d time.Duration) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if kind == "connect" {
		s.connects = append(s.connects, d)
		s.connected++
	} else if kind == "first" {
		s.firsts = append(s.firsts, d)
	} else {
		s.queries = append(s.queries, d)
	}
}

func (s *stats) fail(err error) {
	// The reason, without the database's name, so failures group.
	msg := err.Error()
	if i := strings.LastIndex(msg, "): "); i > 0 {
		msg = msg[i+3:]
	}
	if i := strings.Index(msg, "(SQLSTATE"); i > 0 {
		msg = msg[:i]
	}
	msg = strings.TrimSpace(msg)
	if len(msg) > 90 {
		msg = msg[:90]
	}
	s.mu.Lock()
	s.errors[msg]++
	s.mu.Unlock()
}

// drain takes the window's samples.
func (s *stats) drain() ([]time.Duration, []time.Duration, []time.Duration, map[string]int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c, f, q, e := s.connects, s.firsts, s.queries, s.errors
	s.connects, s.firsts, s.queries, s.errors = nil, nil, nil, map[string]int{}
	return c, f, q, e
}

func pct(d []time.Duration, p float64) string {
	if len(d) == 0 {
		return "-"
	}
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	return d[int(float64(len(d)-1)*p)].Round(time.Millisecond).String()
}

func random(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func main() {
	run := random(3)
	// The mix: 10% active 5 minutes, 10% 1 minute, 40% 10 seconds, 40% 5 seconds.
	lifetime := func() time.Duration {
		switch r := mrand.IntN(10); {
		case r == 0:
			return 5 * time.Minute
		case r == 1:
			return time.Minute
		case r < 6:
			return 10 * time.Second
		default:
			return 5 * time.Second
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), runFor)
	defer cancel()
	s := &stats{errors: map[string]int{}}
	var started, active, failedConnects atomic.Int64
	var wg sync.WaitGroup
	begin := time.Now()

	session := func(i int, life time.Duration) {
		defer wg.Done()
		name := fmt.Sprintf("sim-%s-%d", run, i)
		url := fmt.Sprintf("postgres://postgres:%s@%s.%s/postgres?sslmode=verify-full&connect_timeout=60", random(10), name, suffix)
		t := time.Now()
		conn, err := pgx.Connect(ctx, url)
		if err != nil {
			failedConnects.Add(1)
			s.fail(err)
			return
		}
		s.add("connect", time.Since(t))
		defer conn.Close(context.Background())
		active.Add(1)
		defer active.Add(-1)
		f := time.Now()
		if _, err := conn.Exec(ctx, "CREATE TABLE IF NOT EXISTS t (id bigserial PRIMARY KEY, v text)"); err != nil {
			s.fail(err)
			return
		}
		s.add("first", time.Since(f))
		until := time.Now().Add(life)
		for time.Now().Before(until) && ctx.Err() == nil {
			q := time.Now()
			var id int64
			err := conn.QueryRow(ctx, "INSERT INTO t (v) VALUES ($1) RETURNING id", random(16)).Scan(&id)
			if err == nil {
				var v string
				err = conn.QueryRow(ctx, "SELECT v FROM t WHERE id = $1", id).Scan(&v)
			}
			if err != nil {
				if ctx.Err() == nil {
					s.fail(err)
				}
				return
			}
			s.add("query", time.Since(q))
			select {
			case <-ctx.Done():
			case <-time.After(interval):
			}
		}
	}

	// Arrivals, spread evenly over each second, for the whole run (or until
	// SIM_TOTAL have started, when it is set).
	go func() {
		i := 0
		for sec := 0; (total <= 0 || i < total) && ctx.Err() == nil; sec++ {
			secondStart := begin.Add(time.Duration(sec) * time.Second)
			n := rateAt(sec)
			for k := 0; k < n && (total <= 0 || i < total) && ctx.Err() == nil; k++ {
				time.Sleep(time.Until(secondStart.Add(time.Duration(k) * time.Second / time.Duration(n))))
				wg.Add(1)
				started.Add(1)
				go session(i, lifetime())
				i++
			}
			time.Sleep(time.Until(secondStart.Add(time.Second)))
		}
	}()

	report := time.NewTicker(10 * time.Second)
	defer report.Stop()
	if base == 0 {
		fmt.Printf("run %s: 20-40 new databases a second for %s\n", run, runFor)
	} else {
		fmt.Printf("run %s: %d new databases a second, bursts %v, for %s\n", run, base, bursts, runFor)
	}
	fmt.Println("time  started connected active failed | connect p50 p95 max | first p50 p95 max | queries p50 p95 p99 max | errors")
	var all, allConnects, allFirsts []time.Duration
	for ctx.Err() == nil {
		<-report.C
		c, f, q, e := s.drain()
		all = append(all, q...)
		allConnects = append(allConnects, c...)
		allFirsts = append(allFirsts, f...)
		fmt.Printf("%4ds %5d %5d %5d %4d | %s %s %s | %s %s %s | %6d %s %s %s %s | %v\n",
			int(time.Since(begin).Seconds()), started.Load(), s.connected, active.Load(), failedConnects.Load(),
			pct(c, 0.5), pct(c, 0.95), pct(c, 1), pct(f, 0.5), pct(f, 0.95), pct(f, 1),
			len(q), pct(q, 0.5), pct(q, 0.95), pct(q, 0.99), pct(q, 1), e)
	}
	wg.Wait()
	c, f, q, _ := s.drain()
	all, allConnects, allFirsts = append(all, q...), append(allConnects, c...), append(allFirsts, f...)
	fmt.Printf("done: %d started, %d connected, %d failed to connect\n", started.Load(), s.connected, failedConnects.Load())
	fmt.Printf("connect p50 %s p95 %s p99 %s max %s; first statement p50 %s p95 %s p99 %s max %s; queries p50 %s p99 %s max %s\n",
		pct(allConnects, 0.5), pct(allConnects, 0.95), pct(allConnects, 0.99), pct(allConnects, 1),
		pct(allFirsts, 0.5), pct(allFirsts, 0.95), pct(allFirsts, 0.99), pct(allFirsts, 1),
		pct(all, 0.5), pct(all, 0.99), pct(all, 1))
	os.Exit(0)
}
