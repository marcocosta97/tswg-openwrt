// SPDX-FileCopyrightText: 2026 Marco Costa
// SPDX-License-Identifier: BSD-3-Clause

package main

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/wgengine/filter"
	"tailscale.com/wgengine/tswg"
)

// Expand CIDRs against the actual host addresses, never against the exit's /0s.
type alphaMap struct {
	Cached            bool
	SelfNode          tailcfg.Node
	Peers             []tailcfg.Node
	PacketFilterRules []tailcfg.FilterRule
}

func expired(n *tailcfg.Node, now time.Time) bool {
	return n.Expired || !n.KeyExpiry.IsZero() && !n.KeyExpiry.After(now.Add(6*time.Second))
}

func hostPair(n *tailcfg.Node, remote bool, now time.Time) bool {
	// MachineAuthorized is the local machine status. The control server
	// omits it on remote peers. current verifies their host routes by key.
	if (!remote && !n.MachineAuthorized) || n.Key.IsZero() || expired(n, now) || n.IsJailed || n.IsWireGuardOnly ||
		n.UnsignedPeerAPIOnly || n.SelfNodeV4MasqAddrForThisPeer != nil || n.SelfNodeV6MasqAddrForThisPeer != nil ||
		len(n.Addresses) != 2 || !n.Addresses[0].Addr().Is4() || !n.Addresses[1].Addr().Is6() {
		return false
	}
	for _, p := range n.Addresses {
		if !p.IsSingleIP() || p.Addr().Is4In6() || !p.Addr().IsGlobalUnicast() ||
			n.AllowedIPs != nil && !slices.Contains(n.AllowedIPs, p) {
			return false
		}
	}
	for _, p := range n.AllowedIPs {
		// Route advertisements never supply source addresses for grants.
		if !slices.Contains(n.Addresses, p) && (!remote || !p.IsValid() || p != p.Masked() || p.Addr().Is4In6()) {
			return false
		}
	}
	return true
}

func grants(snapshot *alphaMap, peerKey string, shields bool, now time.Time) (string, error) {
	self := &snapshot.SelfNode
	if snapshot.Cached || !hostPair(self, false, now) {
		return "", errors.New("unverified client")
	}
	keys := map[key.NodePublic]bool{self.Key: true}
	addresses := map[netip.Prefix]bool{self.Addresses[0]: true, self.Addresses[1]: true}
	foundExit := false
	for i := range snapshot.Peers {
		peer := &snapshot.Peers[i]
		exit := peer.Key.String() == peerKey
		if keys[peer.Key] || !hostPair(peer, true, now) {
			return "", errors.New("unverified peer")
		}
		keys[peer.Key] = true
		foundExit = foundExit || exit
		for _, src := range peer.Addresses {
			if addresses[src] {
				return "", errors.New("overlapping addresses")
			}
			addresses[src] = true
		}
	}
	if !foundExit {
		return "", errors.New("unverified exit")
	}
	if shields {
		return "", nil
	}
	for _, r := range snapshot.PacketFilterRules {
		if len(r.CapGrant) != 0 && len(r.DstPorts) != 0 {
			return "", errors.New("mixed application and network grant")
		}
		for _, n := range r.IPProto {
			if n != 6 && n != 17 && n != 1 && n != 58 {
				return "", errors.New("unsupported protocol")
			}
		}
	}
	matches, err := filter.MatchesFromFilterRules(snapshot.PacketFilterRules)
	if err != nil {
		return "", errors.New("invalid filter")
	}
	var rules strings.Builder
	for _, m := range matches {
		// Application grants have no network destinations.
		if len(m.Dsts) == 0 {
			continue
		}
		if len(m.SrcCaps) != 0 {
			return "", errors.New("source capability")
		}
		for j := range snapshot.Peers {
			peer := &snapshot.Peers[j]
			for i, family := range []string{"ip", "ip6"} {
				src, dst := peer.Addresses[i].Addr(), self.Addresses[i].Addr()
				if !m.SrcsContains(src) {
					continue
				}
				for _, d := range m.Dsts {
					if !d.Net.Contains(dst) {
						continue
					}
					first, last := d.Ports.First, d.Ports.Last
					if first > last {
						return "", errors.New("invalid range")
					}
					ports := fmt.Sprint(first)
					if first != last {
						ports += fmt.Sprintf("-%d", last)
					}
					for _, proto := range m.IPProto.AsSlice() {
						var transport string
						switch proto {
						case 6:
							transport = "tcp"
						case 17:
							transport = "udp"
						default:
							continue // No inbound ICMP requests in the client profile.
						}
						fmt.Fprintf(&rules, "add rule inet tswg_alpha grants %s saddr %s %s daddr %s %s dport %s ct direction original accept\n", family, src, family, dst, transport, ports)
						if rules.Len() > 32768 {
							return "", errors.New("filter too large")
						}
					}
				}
			}
		}
	}
	return rules.String(), nil
}

func current(ctx context.Context, client *local.Client, peerKey string, dev *tswg.Device) (string, error) {
	status, err := client.StatusWithoutPeers(ctx)
	if err != nil || status.BackendState != "Running" || status.Self == nil || status.ExitNodeStatus == nil {
		return "", errors.New("waiting for exit")
	}
	snapshot, err := local.GetDebugResultJSON[alphaMap](ctx, client, "current-netmap")
	if err != nil || dev == nil || snapshot.SelfNode.Key != status.Self.PublicKey || dev.PublicKey != status.Self.PublicKey {
		return "", errors.New("client identity mismatch")
	}
	// On the router, GL selects the exit by stable ID. Require both kernel
	// defaults on that exact peer before deriving any inbound permissions.
	if peerKey == "" {
		if !status.ExitNodeStatus.Online || status.ExitNodeStatus.ID == "" {
			return "", errors.New("exit offline")
		}
		for i := range snapshot.Peers {
			p := &snapshot.Peers[i]
			if p.StableID == status.ExitNodeStatus.ID {
				peerKey = p.Key.String()
			}
		}
		if peerKey == "" {
			return "", errors.New("selected exit missing")
		}
		var v4, v6 bool
		for _, p := range dev.Peers {
			if p.PublicKey.String() != peerKey {
				continue
			}
			for _, ip := range p.AllowedIPs {
				if ip.Bits() == 0 {
					if ip.Addr().Is4() {
						v4 = true
					} else {
						v6 = true
					}
				}
			}
		}
		if !v4 || !v6 {
			return "", errors.New("exit routes missing")
		}
	}
	// A default route on the exit must never stand in for a missing host route.
	owners := make(map[netip.Prefix]key.NodePublic)
	for _, p := range dev.Peers {
		for _, ip := range p.AllowedIPs {
			if ip.Bits() == 0 && p.PublicKey.String() != peerKey {
				return "", errors.New("kernel exit mismatch")
			}
			if ip.IsSingleIP() {
				if _, exists := owners[ip]; exists {
					return "", errors.New("ambiguous kernel address")
				}
				owners[ip] = p.PublicKey
			}
		}
	}
	ids := map[tailcfg.StableNodeID]bool{snapshot.SelfNode.StableID: true}
	now := time.Now()
	active := snapshot.Peers[:0]
	for i := range snapshot.Peers {
		p := &snapshot.Peers[i]
		if p.StableID == "" || ids[p.StableID] || (p.Key.String() == peerKey) != (p.StableID == status.ExitNodeStatus.ID) {
			return "", errors.New("peer identity mismatch")
		}
		ids[p.StableID] = true
		// Tailscale retains expired nodes in the map but withdraws their routes.
		if p.StableID != status.ExitNodeStatus.ID && expired(p, now) {
			continue
		}
		// Match Tailscale's routemanager.peerViewOf during incomplete sign-in.
		// A peer without discovery or a relay must have no host routes.
		if p.StableID != status.ExitNodeStatus.ID && p.DiscoKey.IsZero() && p.HomeDERP == 0 && !p.IsWireGuardOnly {
			for _, ip := range p.Addresses {
				if _, ok := owners[ip]; ok {
					return "", errors.New("unexpected kernel host route")
				}
			}
			continue
		}
		for _, ip := range p.Addresses {
			if owners[ip] != p.Key {
				return "", errors.New("kernel peer mismatch")
			}
		}
		active = append(active, *p)
	}
	snapshot.Peers = active
	prefs, err := client.GetPrefs(ctx)
	if err != nil || !prefs.WantRunning || len(prefs.AdvertiseRoutes) != 0 {
		return "", errors.New("unsupported client preferences")
	}
	ports, err := grants(&snapshot, peerKey, prefs.ShieldsUp, now)
	if err != nil || prefs.ShieldsUp {
		return "", err
	}
	// Tailscale handles TSMP independently of application ports.
	var rules strings.Builder
	rules.WriteString(ports)
	for i := range snapshot.Peers {
		src, dst := snapshot.Peers[i].Addresses, snapshot.SelfNode.Addresses
		fmt.Fprintf(&rules, "add rule inet tswg_alpha grants ip saddr %s ip daddr %s ip protocol 99 counter accept\n", src[0].Addr(), dst[0].Addr())
		fmt.Fprintf(&rules, "add rule inet tswg_alpha grants ip6 saddr %s ip6 daddr %s ip6 nexthdr 99 counter accept\n", src[1].Addr(), dst[1].Addr())
		if rules.Len() > 32768 {
			return "", errors.New("filter too large")
		}
	}
	return rules.String(), nil
}
