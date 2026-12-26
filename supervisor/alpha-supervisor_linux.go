// SPDX-FileCopyrightText: 2026 Marco Costa
// SPDX-License-Identifier: BSD-3-Clause

// Foreground supervisor for the GL service. The kernel lease
// covers admitted inbound traffic even if this process stops responding.
package main

import (
	"context"

	"log"
	"os"
	"os/exec"

	"runtime"
	"strings"
	"syscall"
	"time"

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

func nft(batch string) error {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	c := exec.CommandContext(ctx, "/usr/sbin/nft", "-f", "-")
	c.Stdin = strings.NewReader(batch)
	c.Stderr = os.Stderr
	return c.Run()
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
				}
			}
		}()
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
	client := &local.Client{Socket: "/var/run/tailscale/tailscaled.sock", UseSocketOnly: true, OmitAuth: true}
	const renew = "add element inet tswg_alpha live { \"tailscale0\" }\n"
	const check = "delete element inet tswg_alpha live { \"tailscale0\" }\n"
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
		var batch string
		if rules != previous {
			batch = "flush chain inet tswg_alpha grants\n" + rules
		}
		if previous != "" {
			batch += check
		}
		if rules != "" {
			batch += renew
		}
		if batch == "" {
			batch = "list chain inet tswg_alpha inbound\n"
		}
		if err := nft(batch); err != nil {
			return err
		}
		if rules != previous {
			log.Printf("tswg: installed %d inbound rules", strings.Count(rules, "\n"))
		}
		previous = rules
	}
}

func validInvocation() bool {
	return len(os.Args) == 5 && os.Args[1] == "--port" && os.Args[2] == "41641" &&
		os.Args[3] == "--state" && os.Args[4] == "/etc/tailscale/tailscaled.state"
}
