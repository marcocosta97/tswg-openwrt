// SPDX-FileCopyrightText: 2026 Marco Costa
// SPDX-License-Identifier: BSD-3-Clause

// Foreground supervisor for the GL service. The kernel lease
// covers admitted inbound traffic even if this process stops responding.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"tailscale.com/client/local"
	"tailscale.com/wgengine/tswg"
)

// GL can stop the supervisor before its deferred cleanup. Replace the
// private table in one transaction so no old lease or grant survives.
const barrier = `add table inet tswg_alpha
delete table inet tswg_alpha
create table inet tswg_alpha
table inet tswg_alpha {
    set live { type ifname; flags timeout; timeout 4s; }
    chain grants {}
    chain inbound {
        type filter hook input priority -150; policy accept;
        iifname "tailscale0-svc" drop
        iifname != "tailscale0" return
        ct state invalid drop
        ct direction reply ct state established accept
        iifname @live jump grants
        counter drop
    }
    chain forward {
        type filter hook forward priority -150; policy accept;
        iifname "tailscale0-svc" drop
        iifname "tailscale0" ct direction reply ct state established accept
        iifname "tailscale0" counter drop
    }
}
`

const (
	firewallState = "/var/run/tswg.firewall"
	inspect       = "list table inet tswg_alpha\n"
	renew         = "add element inet tswg_alpha live { \"tailscale0\" }\n"
	check         = "delete element inet tswg_alpha live { \"tailscale0\" }\n"
)

// Exclude counters (-s) and the expiring element from the fingerprint.
// package/tswg.sh also checks it before removing a leftover table.
func fingerprint(table []byte) string {
	h := sha256.New()
	for line := range bytes.Lines(table) {
		if !bytes.HasPrefix(bytes.TrimSpace(line), []byte("elements = ")) {
			h.Write(line)
		}
	}
	return fmt.Sprintf("%x", h.Sum(nil))
}

func nftBatch(batch string, inspectTable bool) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if inspectTable {
		batch = inspect + batch
	}
	c := exec.CommandContext(ctx, "/usr/sbin/nft", "-s", "-n", "-f", "-")
	c.Stdin = strings.NewReader(batch)
	c.Stderr = os.Stderr
	if !inspectTable {
		return "", c.Run()
	}
	out, err := c.Output()
	if err != nil {
		return "", err
	}
	if !bytes.Contains(out, []byte("chain inbound {")) || !bytes.Contains(out, []byte("chain forward {")) || !bytes.Contains(out, []byte("chain grants {")) {
		return "", errors.New("incomplete tswg firewall")
	}
	return fingerprint(out), nil
}

func nft(batch string) error {
	_, err := nftBatch(batch, false)
	return err
}

func installPolicy(rules string) (string, error) {
	batch := barrier
	if rules != "" {
		batch += rules + renew
	}
	if err := nft(batch); err != nil {
		return "", err
	}
	return recordPolicy(rules)
}

// nft lists the pre-transaction view. Capture the committed state separately.
func recordPolicy(rules string) (string, error) {
	digest, err := nftBatch("", true)
	if err != nil {
		return "", err
	}
	kind := "control"
	if strings.Contains(rules, " dport ") {
		kind = "live"
	}
	if err := os.WriteFile(firewallState+".new", []byte(digest+" "+kind+"\n"), 0600); err != nil {
		return "", err
	}
	return digest, os.Rename(firewallState+".new", firewallState)
}

func (r policyReport) summary(err error, now time.Time) string {
	reason := "verified"
	if err != nil {
		reason = strings.ReplaceAll(err.Error(), " ", "_")
	} else if r.shields {
		reason = "shields_up"
	}
	age := "unknown"
	if !r.handshake.IsZero() && !r.handshake.After(now) {
		age = fmt.Sprintf("%ds", int64(now.Sub(r.handshake)/time.Second))
	}
	return fmt.Sprintf("exit_node=%s\nconnection=%s\nlast_handshake=%s\npolicy=%s\nrestricted_peers=%d", r.exit, r.path, age, reason, r.skipped)
}

// Both trees must already exist on the same filesystem. Never fall back
// to two renames: a power loss between them would break both CLI symlinks.
func exchangePackages(dir string) error {
	return unix.Renameat2(unix.AT_FDCWD, dir+"/tswg", unix.AT_FDCWD, dir+"/tswg.previous", unix.RENAME_EXCHANGE)
}

func diagnostics(ctx context.Context) {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	report := policyReport{exit: "unknown", path: "unknown", version: "unknown"}
	_, err := evaluate(ctx, localClient(), "", kernelDevice(), &report)
	fmt.Printf("tailscale=%s\n%s\n", report.version, report.summary(err, time.Now()))
}

func localClient() *local.Client {
	return &local.Client{Socket: "/var/run/tailscale/tailscaled.sock", UseSocketOnly: true, OmitAuth: true}
}

func kernelDevice() *tswg.Device {
	c, err := tswg.Open()
	if err != nil {
		return nil
	}
	defer c.Close()
	dev, err := c.Device("tailscale0")
	if err != nil {
		return nil
	}
	return dev
}

func runDaemon(ctx context.Context, peer, daemon string, args []string) error {
	if err := nft(barrier); err != nil {
		return err
	}
	if peer == "" {
		defer func() {
			_, mainErr := os.Stat("/sys/class/net/tailscale0")
			_, svcErr := os.Stat("/sys/class/net/tailscale0-svc")
			if os.IsNotExist(mainErr) && os.IsNotExist(svcErr) {
				if err := nft("delete table inet tswg_alpha\n"); err != nil {
					log.Print(err)
				} else {
					_ = os.Remove(firewallState)
					_ = os.Remove(firewallState + ".new")
				}
			}
		}()
	}
	digest, err := recordPolicy("")
	if err != nil {
		return err
	}
	// Pdeathsig follows the Linux parent thread.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	child := exec.Command(daemon, args...)
	child.Stdout, child.Stderr = os.Stdout, os.Stderr
	child.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}
	if err := child.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- child.Wait() }()
	defer func() {
		_ = nft("flush set inet tswg_alpha live\n")
		if child.Process.Signal(syscall.SIGTERM) == nil {
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				_ = child.Process.Kill()
				<-done
			}
		}
	}()
	client := localClient()
	lastAudit := time.Now()
	timer := time.NewTicker(time.Second)
	defer timer.Stop()
	var previous, reason string
	for {
		select {
		case <-ctx.Done():
			return nil
		case err := <-done:
			return err
		case <-timer.C:
		}
		read, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		rules, err := current(read, client, peer, kernelDevice())
		cancel()
		message := "policy verified"
		if err != nil {
			message = err.Error()
			rules = ""
		}
		if message != reason {
			log.Print("tswg: ", message)
			reason = message
		}
		if rules != previous {
			digest, err = installPolicy(rules)
			if err != nil {
				return err
			}
			lastAudit = time.Now()
			log.Printf("tswg: installed %d inbound rules", strings.Count(rules, "\n"))
		} else {
			// Reuse the lease renewal process. No additional timer or listener.
			audit := time.Since(lastAudit) >= 3*time.Second
			var batch string
			if rules != "" {
				batch = check + renew
			} else if !audit {
				continue
			}
			got, checkErr := nftBatch(batch, audit)
			if checkErr == nil && audit && got != digest {
				checkErr = errors.New("firewall rules changed")
			}
			if checkErr != nil {
				log.Printf("tswg: %v, restoring closed policy", checkErr)
				digest, err = installPolicy("")
				if err != nil {
					return err
				}
				rules = ""
			}
			if audit {
				lastAudit = time.Now()
			}
		}
		previous = rules
	}
}

func validInvocation() bool {
	return len(os.Args) == 5 && os.Args[1] == "--port" && os.Args[2] == "41641" &&
		os.Args[3] == "--state" && os.Args[4] == "/etc/tailscale/tailscaled.state"
}
