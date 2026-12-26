// SPDX-FileCopyrightText: 2026 Marco Costa
// SPDX-License-Identifier: BSD-3-Clause

// Bind-mounted over the GL daemon only while acceleration is armed.
package main

import (
	"context"
	"errors"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

const binary = "/usr/libexec/tswg/tswgd"

func launch(ctx context.Context) error {
	if filepath.Base(os.Args[0]) == "tailscale" {
		return syscall.Exec(binary, os.Args, os.Environ())
	}
	if len(os.Args) == 2 && (os.Args[1] == "--cleanup" || os.Args[1] == "--version" || os.Args[1] == "version") {
		return syscall.Exec(binary, os.Args, os.Environ())
	}
	if !validInvocation() {
		return errors.New("unsupported GL daemon arguments")
	}
	lock, err := os.OpenFile("/var/run/tswg.lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	if _, err := os.Stat("/sys/module/tswg"); err != nil {
		return err
	}
	for _, name := range []string{"tailscale0", "tailscale0-svc"} {
		if _, err := os.Stat("/sys/class/net/" + name); !os.IsNotExist(err) {
			return errors.New("tunnel still present")
		}
	}
	if err := os.Setenv("TS_DEBUG_TSWG", "1"); err != nil {
		return err
	}
	if err := os.Setenv("TS_DEBUG_DISABLE_UDP_GRO", "1"); err != nil {
		return err
	}
	// GL's pgrep -f tailscaled must match only the supervisor. The daemon
	// derives the same private state file from --statedir.
	args := []string{"--port", "41641", "--statedir=/etc/tswg"}
	return runDaemon(ctx, "", binary, args)
}
func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	if err := launch(ctx); err != nil {
		log.Fatal(err)
	}
}
