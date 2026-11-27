// A density simulation for Agentic Postgres: databases are created by
// connecting to new names, in steps, and every one of them is then kept
// running with a light workload, so that the host has to hold all of them at
// once. SIGUSR1 stops adding databases and keeps the existing ones running;
// SIGTERM ends the run.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	mrand "math/rand/v2"
	"os"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
)

const suffix = "agentic-pg.labs.ubicloud.app"

func envInt(key string, fallback int) int {
	var n int
	if _, err := fmt.Sscan(os.Getenv(key), &n); err != nil {
		return fallback
	}
	return n
}

var (
	step      = envInt("DEN_STEP", 50)
	rate      = envInt("DEN_RATE", 5)
	settle    = time.Duration(envInt("DEN_SETTLE", 45)) * time.Second
	maxDBs    = envInt("DEN_MAX", 1500)
	activePct = envInt("DEN_ACTIVE_PCT", 10)
	prefix    = os.Getenv("DEN_PREFIX")
)

type stats struct {
	mu       sync.Mutex
	queries  []time.Duration
	connects []time.Duration
	errors   map[string]int
}

func (s *stats) query(d time.Duration) {
	s.mu.Lock()
	s.queries = append(s.queries, d)
	s.mu.Unlock()
}

func (s *stats) connect(d time.Duration) {
	s.mu.Lock()
	s.connects = append(s.connects, d)
	s.mu.Unlock()
}

func (s *stats) fail(err error) {
	msg := err.Error()
	if i := strings.LastIndex(msg, "): "); i > 0 {
		msg = msg[i+3:]
	}
	if len(msg) > 80 {
		msg = msg[:80]
	}
	s.mu.Lock()
	s.errors[msg]++
	s.mu.Unlock()
}

func (s *stats) drain() ([]time.Duration, []time.Duration, map[string]int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	q, c, e := s.queries, s.connects, s.errors
	s.queries, s.connects, s.errors = nil, nil, map[string]int{}
	return q, c, e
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
	if prefix == "" {
		prefix = "den-" + random(2)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := &stats{errors: map[string]int{}}
	var started, holding, failed atomic.Int64
	var stopAdding atomic.Bool

	signals := make(chan os.Signal, 2)
	signal.Notify(signals, syscall.SIGUSR1, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		for sig := range signals {
			if sig == syscall.SIGUSR1 {
				stopAdding.Store(true)
				fmt.Printf("%s STOP-ADDING at %d holding\n", time.Now().UTC().Format("15:04:05"), holding.Load())
			} else {
				cancel()
			}
		}
	}()

	session := func(i int) {
		name := fmt.Sprintf("%s-%d", prefix, i)
		url := fmt.Sprintf("postgres://postgres:%s@%s.%s/postgres?sslmode=require&connect_timeout=60", random(10), name, suffix)
		t := time.Now()
		conn, err := pgx.Connect(ctx, url)
		if err != nil {
			failed.Add(1)
			s.fail(err)
			return
		}
		s.connect(time.Since(t))
		defer conn.Close(context.Background())
		if _, err := conn.Exec(ctx, "CREATE TABLE t (id bigserial PRIMARY KEY, v text); INSERT INTO t (v) SELECT md5(g::text) FROM generate_series(1, 1000) g"); err != nil {
			failed.Add(1)
			s.fail(err)
			return
		}
		holding.Add(1)
		defer holding.Add(-1)
		every := 15 * time.Second
		if mrand.IntN(100) < activePct {
			every = time.Second
		}
		// Spread the first query so that databases created together do not
		// stay in lockstep.
		next := time.Now().Add(time.Duration(mrand.Int64N(int64(every))))
		for ctx.Err() == nil {
			select {
			case <-ctx.Done():
				return
			case <-time.After(time.Until(next)):
			}
			next = next.Add(every)
			q := time.Now()
			var n int64
			err := conn.QueryRow(ctx, "SELECT count(*) FROM t WHERE id > (SELECT max(id) - 100 FROM t)").Scan(&n)
			if err == nil {
				_, err = conn.Exec(ctx, "INSERT INTO t (v) VALUES ($1)", random(16))
			}
			if err != nil {
				if ctx.Err() == nil {
					s.fail(err)
				}
				return
			}
			s.query(time.Since(q))
		}
	}

	begin := time.Now()
	go func() {
		i := 0
		for !stopAdding.Load() && ctx.Err() == nil && i < maxDBs {
			for k := 0; k < step && !stopAdding.Load() && ctx.Err() == nil; k++ {
				go session(i)
				started.Add(1)
				i++
				time.Sleep(time.Second / time.Duration(rate))
			}
			deadline := time.Now().Add(settle)
			for time.Now().Before(deadline) && !stopAdding.Load() && ctx.Err() == nil {
				time.Sleep(time.Second)
			}
			fmt.Printf("%s STEP started=%d holding=%d failed=%d\n", time.Now().UTC().Format("15:04:05"),
				started.Load(), holding.Load(), failed.Load())
		}
	}()

	fmt.Printf("density run %s: steps of %d at %d/s, %s settle, %d%% active\n", prefix, step, rate, settle, activePct)
	report := time.NewTicker(10 * time.Second)
	defer report.Stop()
	for ctx.Err() == nil {
		select {
		case <-ctx.Done():
		case <-report.C:
			q, c, e := s.drain()
			fmt.Printf("%s %4ds started=%d holding=%d failed=%d | connect p50 %s max %s | queries %d p50 %s p99 %s max %s | %v\n",
				time.Now().UTC().Format("15:04:05"), int(time.Since(begin).Seconds()), started.Load(), holding.Load(), failed.Load(),
				pct(c, 0.5), pct(c, 1), len(q), pct(q, 0.5), pct(q, 0.99), pct(q, 1), e)
		}
	}
	fmt.Println("ended")
}
