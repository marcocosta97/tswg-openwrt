// SPDX-FileCopyrightText: 2026 Marco Costa
// SPDX-License-Identifier: BSD-3-Clause

package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/wgengine/tswg"
)

func alphaFixture() alphaMap {
	node := func(v4, v6 string) tailcfg.Node {
		return tailcfg.Node{Key: key.NewNode().Public(), MachineAuthorized: true, Addresses: []netip.Prefix{netip.MustParsePrefix(v4), netip.MustParsePrefix(v6)}}
	}
	peer := node("100.65.1.8/32", "fd7a:115c:a1e0::8/128")
	peer.AllowedIPs = append(peer.Addresses, netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0"))
	return alphaMap{SelfNode: node("100.65.2.9/32", "fd7a:115c:a1e0::9/128"), Peers: []tailcfg.Node{peer}, PacketFilterRules: []tailcfg.FilterRule{
		{SrcIPs: []string{"100.65.1.0/24"}, IPProto: []int{6}, DstPorts: []tailcfg.NetPortRange{{IP: "100.65.2.9", Ports: tailcfg.PortRange{First: 22, Last: 24}}}},
		{SrcIPs: []string{"fd7a:115c:a1e0::8"}, IPProto: []int{17}, DstPorts: []tailcfg.NetPortRange{{IP: "*", Ports: tailcfg.PortRange{First: 53, Last: 53}}}},
	}}
}

func TestIndependentGrants(t *testing.T) {
	s := alphaFixture()
	k := s.Peers[0].Key.String()
	check := func(shields bool, want string) {
		t.Helper()
		rules, err := grants(&s, k, shields, time.Now())
		if err != nil || rules != want {
			t.Fatalf("got %q %v, want %q", rules, err, want)
		}
	}
	const tcp = "add rule inet tswg_alpha grants ip saddr 100.65.1.8 ip daddr 100.65.2.9 tcp dport 22-24 ct direction original accept\n"
	const udp = "add rule inet tswg_alpha grants ip6 saddr fd7a:115c:a1e0::8 ip6 daddr fd7a:115c:a1e0::9 udp dport 53 ct direction original accept\n"
	check(false, tcp+udp)
	check(true, "")
	app := tailcfg.FilterRule{SrcIPs: []string{"*"}, CapGrant: []tailcfg.CapGrant{{
		Dsts:   []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0")},
		CapMap: tailcfg.PeerCapMap{"example.test/app": nil},
	}}}
	s.PacketFilterRules = append(s.PacketFilterRules, app)
	check(false, tcp+udp)
	s.PacketFilterRules[0].DstPorts[0].IP = "100.65.2.10"
	check(false, udp)
	s.PacketFilterRules[1].SrcIPs = []string{"fd7a:115c:a1e0::7"}
	check(false, "")
	s.PacketFilterRules = []tailcfg.FilterRule{app}
	check(false, "")
	s.PacketFilterRules = nil
	check(false, "")
	s.PacketFilterRules = tailcfg.FilterAllowAll
	rules, err := grants(&s, k, false, time.Now())
	if err != nil || strings.Count(rules, "\n") != 4 || strings.Contains(rules, "/0") || strings.Contains(rules, "*") {
		t.Fatal("wildcard not limited to host pair")
	}
}

func TestRejectInvalidSnapshot(t *testing.T) {
	now := time.Now()
	for name, change := range map[string]func(*alphaMap){
		"single-stack client": func(s *alphaMap) { s.SelfNode.Addresses = s.SelfNode.Addresses[:1] },
		"single-stack exit":   func(s *alphaMap) { s.Peers[0].Addresses = s.Peers[0].Addresses[:1] },
		"cached":              func(s *alphaMap) { s.Cached = true },
		"duplicate peer":      func(s *alphaMap) { s.Peers = append(s.Peers, s.Peers[0]) },
		"wrong key":           func(s *alphaMap) { s.Peers[0].Key = key.NewNode().Public() },
		"expired":             func(s *alphaMap) { s.Peers[0].KeyExpiry = now.Add(time.Second) },
		"jailed":              func(s *alphaMap) { s.Peers[0].IsJailed = true },
		"unauthorized":        func(s *alphaMap) { s.SelfNode.MachineAuthorized = false },
		"overlap":             func(s *alphaMap) { s.SelfNode.Addresses = s.Peers[0].Addresses },
		"rewritten":           func(s *alphaMap) { s.Peers[0].SelfNodeV4MasqAddrForThisPeer = new(netip.Addr) },
		"unmasked route": func(s *alphaMap) {
			s.Peers[0].AllowedIPs = append(s.Peers[0].AllowedIPs, netip.MustParsePrefix("10.1.2.3/8"))
		},
		"partial":   func(s *alphaMap) { s.PacketFilterRules[1].SrcIPs = append(s.PacketFilterRules[1].SrcIPs, "invalid") },
		"range":     func(s *alphaMap) { s.PacketFilterRules[1].DstPorts[0].Ports.First = 60 },
		"protocol":  func(s *alphaMap) { s.PacketFilterRules[1].IPProto = []int{17, 256} },
		"cap":       func(s *alphaMap) { s.PacketFilterRules[1].SrcIPs = []string{"cap:test"} },
		"cap grant": func(s *alphaMap) { s.PacketFilterRules[1].CapGrant = []tailcfg.CapGrant{{}} },
	} {
		s := alphaFixture()
		k := s.Peers[0].Key.String()
		change(&s)
		if rules, err := grants(&s, k, false, now); err == nil || rules != "" {
			t.Errorf("%s produced %q, %v", name, rules, err)
		}
	}
}

type labAPI map[string]any

func (a labAPI) RoundTrip(req *http.Request) (*http.Response, error) {
	v, ok := a[req.Method+" "+req.URL.RequestURI()]
	if !ok {
		return &http.Response{StatusCode: 404, Body: http.NoBody}, nil
	}
	data, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(string(data)))}, nil
}

func TestMixedTailnet(t *testing.T) {
	s := alphaFixture()
	s.Peers[0].StableID = "exit"
	s.PacketFilterRules = tailcfg.FilterAllowAll
	exit := s.Peers[0]
	dev := &tswg.Device{PublicKey: s.SelfNode.Key, Peers: []tswg.Peer{{PublicKey: exit.Key, AllowedIPs: exit.AllowedIPs}}}
	for i := 1; i <= 7; i++ {
		p := tailcfg.Node{
			Key: key.NewNode().Public(), StableID: tailcfg.StableNodeID(fmt.Sprintf("host%d", i)), MachineAuthorized: true, HomeDERP: 1,
			Addresses: []netip.Prefix{netip.MustParsePrefix(fmt.Sprintf("100.66.2.%d/32", i)), netip.MustParsePrefix(fmt.Sprintf("fd7a:115c:a1e0:abcd::%d/128", i))},
		}
		p.AllowedIPs = p.Addresses
		switch i {
		case 1, 2:
			p.AllowedIPs = append(p.AllowedIPs, exit.AllowedIPs[2:]...)
		case 3:
			p.AllowedIPs = append(p.AllowedIPs, netip.MustParsePrefix("10.0.0.0/8"))
		case 4:
			p.Expired = true
		}
		s.Peers = append(s.Peers, p)
		if !p.Expired {
			dev.Peers = append(dev.Peers, tswg.Peer{PublicKey: p.Key, AllowedIPs: p.Addresses})
		}
	}
	status := ipnstate.Status{BackendState: "Running", Self: &ipnstate.PeerStatus{PublicKey: s.SelfNode.Key}, ExitNodeStatus: &ipnstate.ExitNodeStatus{ID: exit.StableID}}
	api := labAPI{"GET /localapi/v0/status?peers=false": &status, "GET /localapi/v0/prefs": &ipn.Prefs{WantRunning: true}, "POST /localapi/v0/debug?action=current-netmap": &s}
	client := &local.Client{Transport: api, OmitAuth: true, UseSocketOnly: true}
	check := func(count int) {
		t.Helper()
		rules, err := current(t.Context(), client, exit.Key.String(), dev)
		if (err != nil) != (count == 0) || strings.Count(rules, "\n") != count*6 || strings.Contains(rules, "10.0.0.0") || strings.Contains(rules, "/0") {
			t.Fatalf("expected %d verified peers, got %d rules and error %v", count, strings.Count(rules, "\n"), err)
		}
		if count == 0 && rules != "" {
			t.Fatal("inconsistent exit left rules installed")
		}
		if count > 0 {
			for i := range s.Peers {
				p := &s.Peers[i]
				for _, ip := range p.Addresses {
					if strings.Contains(rules, "saddr "+ip.Addr().String()+" ") == expired(p, time.Now()) {
						t.Fatalf("unexpected grant for peer %d", i)
					}
				}
			}
		}
	}
	check(7)
	dev.Peers[3].AllowedIPs = s.Peers[3].AllowedIPs
	check(7)
	s.Peers[1].KeyExpiry = time.Now().Add(time.Second)
	check(6)
	s.Peers[1].KeyExpiry = time.Time{}
	dev.Peers[1].AllowedIPs = s.Peers[1].AllowedIPs
	check(0)
	dev.Peers[1].AllowedIPs = s.Peers[1].Addresses
	s.Peers[0].Expired = true
	check(0)
}

func TestLivePolicyInputs(t *testing.T) {
	s := alphaFixture()
	s.Peers[0].StableID = "exit"
	st := ipnstate.Status{BackendState: "Running", Self: &ipnstate.PeerStatus{PublicKey: s.SelfNode.Key},
		ExitNodeStatus: &ipnstate.ExitNodeStatus{ID: "exit"}}
	prefs := ipn.Prefs{WantRunning: true}
	api := labAPI{"GET /localapi/v0/status?peers=false": &st, "GET /localapi/v0/prefs": &prefs,
		"POST /localapi/v0/debug?action=current-netmap": &s}
	c := &local.Client{Transport: api, OmitAuth: true, UseSocketOnly: true}
	dev := &tswg.Device{PublicKey: s.SelfNode.Key, Peers: []tswg.Peer{{PublicKey: s.Peers[0].Key, AllowedIPs: s.Peers[0].AllowedIPs}}}
	exitKey := s.Peers[0].Key.String()
	check := func(allow, invalid bool) {
		t.Helper()
		rules, err := current(t.Context(), c, exitKey, dev)
		if (err != nil) != invalid || strings.Contains(rules, " dport ") != allow || (invalid || prefs.ShieldsUp) && rules != "" {
			t.Fatalf("expected ports=%v invalid=%v, got %q, %v", allow, invalid, rules, err)
		}
	}
	check(true, false)
	prefs.ShieldsUp = true
	check(false, false)
	prefs.ShieldsUp = false
	st.ExitNodeStatus.ID = "different"
	check(false, true)
	st.ExitNodeStatus.ID = "exit"
	s.PacketFilterRules = nil
	check(false, false)
	s.PacketFilterRules = tailcfg.FilterAllowAll
	check(true, false)
	other := tailcfg.Node{
		StableID: "other", MachineAuthorized: true, Key: key.NewNode().Public(),
		Addresses: []netip.Prefix{netip.MustParsePrefix("100.66.1.7/32"), netip.MustParsePrefix("fd7a:115c:a1e0::7/128")},
	}
	s.Peers = append(s.Peers, other)
	// No discovery key or relay yet. Tailscale has not added this peer's routes.
	rules, err := current(t.Context(), c, exitKey, dev)
	if err != nil || rules == "" || strings.Contains(rules, "100.66.1.7") || strings.Contains(rules, "fd7a:115c:a1e0::7 ") {
		t.Fatalf("unexpected rules for a peer still signing in: %q, %v", rules, err)
	}
	s.Peers[1].DiscoKey = key.NewDisco().Public()
	check(false, true)
	s.Peers[1].DiscoKey = key.DiscoPublic{}
	s.Peers[1].HomeDERP = 1
	check(false, true) // The exit still owns /0, but the second host is missing.
	dev.Peers = append(dev.Peers, tswg.Peer{PublicKey: other.Key, AllowedIPs: other.Addresses})
	s.Peers[1].HomeDERP = 0
	check(false, true) // Unexpected host routes must still fail closed.
	s.Peers[1].HomeDERP = 1
	s.PacketFilterRules = alphaFixture().PacketFilterRules
	s.PacketFilterRules = append(s.PacketFilterRules, tailcfg.FilterRule{
		SrcIPs: []string{"100.66.1.7"}, IPProto: []int{6},
		DstPorts: []tailcfg.NetPortRange{{IP: "*", Ports: tailcfg.PortRange{First: 80, Last: 80}}},
	})
	s.Peers[0], s.Peers[1] = s.Peers[1], s.Peers[0]
	rules, err = current(t.Context(), c, exitKey, dev)
	if err != nil || strings.Count(rules, " dport ") != 3 || !strings.Contains(rules, "ip saddr 100.66.1.7 ip daddr 100.65.2.9 tcp dport 80 ") || strings.Count(rules, " 99 counter accept") != 4 {
		t.Fatalf("unexpected peer grants %q: %v", rules, err)
	}
	s.Peers[0], s.Peers[1] = s.Peers[1], s.Peers[0]
	dev.Peers = append(dev.Peers, dev.Peers[1])
	check(false, true)
	dev.Peers = dev.Peers[:2]
	dev.PublicKey = other.Key
	check(false, true)
	dev.PublicKey = s.SelfNode.Key
	dev.Peers[1].PublicKey = s.Peers[0].Key
	check(false, true)
	dev.Peers[1].PublicKey = other.Key
	dev.Peers[1].AllowedIPs = other.Addresses[:1]
	check(false, true)
	dev.Peers[1].AllowedIPs = other.Addresses
	s.Peers[1].StableID = "exit"
	check(false, true)
	s.Peers[1].StableID = "other"
	check(true, false)
	s.PacketFilterRules = nil
	rules, err = current(t.Context(), c, exitKey, dev)
	if err != nil || strings.Count(rules, "\n") != 4 ||
		!strings.Contains(rules, "ip saddr 100.66.1.7 ip daddr 100.65.2.9 ip protocol 99 counter accept") ||
		!strings.Contains(rules, "ip6 saddr fd7a:115c:a1e0::8 ip6 daddr fd7a:115c:a1e0::9 ip6 nexthdr 99 counter accept") {
		t.Fatalf("unexpected TSMP rules %q: %v", rules, err)
	}
	prefs.AdvertiseRoutes = []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}
	check(false, true)
	delete(api, "GET /localapi/v0/prefs")
	check(false, true)
}

func TestSelectedExit(t *testing.T) {
	s := alphaFixture()
	s.Peers[0].StableID = "chosen"
	p := s.Peers[0]
	st := ipnstate.Status{BackendState: "Running", Self: &ipnstate.PeerStatus{PublicKey: s.SelfNode.Key}, ExitNodeStatus: &ipnstate.ExitNodeStatus{ID: p.StableID, Online: true}}
	api := labAPI{"GET /localapi/v0/status?peers=false": &st, "GET /localapi/v0/prefs": &ipn.Prefs{WantRunning: true}, "POST /localapi/v0/debug?action=current-netmap": &s}
	c := &local.Client{Transport: api, OmitAuth: true, UseSocketOnly: true}
	dev := &tswg.Device{PublicKey: s.SelfNode.Key, Peers: []tswg.Peer{{PublicKey: p.Key, AllowedIPs: p.AllowedIPs}}}
	check := func(ok bool) {
		t.Helper()
		rules, err := current(t.Context(), c, "", dev)
		if (err == nil) != ok || (rules != "") != ok {
			t.Fatalf("ok=%v err=%v rules=%q", ok, err, rules)
		}
	}
	check(true)
	s.Peers[0].MachineAuthorized = false // omitted in a real peer snapshot
	check(true)
	s.SelfNode.MachineAuthorized = false
	check(false)
	s.SelfNode.MachineAuthorized = true
	s.Peers[0].IsJailed = true
	check(false)
	s.Peers[0].IsJailed = false
	st.ExitNodeStatus.Online = false
	check(false)
	st.ExitNodeStatus.Online = true
	st.ExitNodeStatus.ID = "other"
	check(false)
	st.ExitNodeStatus.ID = p.StableID
	dev.Peers[0].AllowedIPs = p.AllowedIPs[:3]
	check(false)
	dev.Peers = append(dev.Peers, tswg.Peer{PublicKey: key.NewNode().Public(), AllowedIPs: p.AllowedIPs[3:]})
	check(false)
}

func TestFirewallFingerprint(t *testing.T) {
	const rules = "table inet tswg_alpha {\n\tset live {\n\t}\n\tchain inbound { counter drop }\n}\n"
	live := strings.Replace(rules, "live {", "live {\n\t\telements = { \"tailscale0\" expires 3s }", 1)
	want := fingerprint([]byte(rules))
	if fingerprint([]byte(live)) != want {
		t.Fatal("lease renewal changed the policy fingerprint")
	}
	if fingerprint([]byte(strings.Replace(live, "counter drop", "", 1))) == want {
		t.Fatal("missing rule went undetected")
	}
}

func TestRestrictedPeerAndDiagnostics(t *testing.T) {
	s := alphaFixture()
	s.Peers[0].StableID = "chosen"
	s.PacketFilterRules = tailcfg.FilterAllowAll
	p := s.Peers[0]
	other := tailcfg.Node{StableID: "other", Key: key.NewNode().Public(), HomeDERP: 1, Addresses: []netip.Prefix{netip.MustParsePrefix("100.66.1.7/32"), netip.MustParsePrefix("fd7a:115c:a1e0::7/128")}}
	s.Peers = append(s.Peers, other)
	st := ipnstate.Status{BackendState: "Running", Self: &ipnstate.PeerStatus{PublicKey: s.SelfNode.Key}, ExitNodeStatus: &ipnstate.ExitNodeStatus{ID: p.StableID, Online: true}}
	prefs := ipn.Prefs{WantRunning: true}
	api := labAPI{"GET /localapi/v0/status?peers=false": &st, "GET /localapi/v0/prefs": &prefs, "POST /localapi/v0/debug?action=current-netmap": &s}
	c := &local.Client{Transport: api, OmitAuth: true, UseSocketOnly: true}
	now := time.Now()
	dev := &tswg.Device{PublicKey: s.SelfNode.Key, Peers: []tswg.Peer{
		{PublicKey: p.Key, AllowedIPs: p.AllowedIPs, Endpoint: netip.MustParseAddrPort("192.0.2.1:41641"), LastHandshake: now.Add(-24 * time.Second)},
		{PublicKey: other.Key, AllowedIPs: other.Addresses},
	}}
	for _, flag := range []*bool{&s.Peers[1].IsJailed, &s.Peers[1].UnsignedPeerAPIOnly, &s.Peers[1].IsWireGuardOnly} {
		*flag = true
		r := policyReport{}
		rules, err := evaluate(t.Context(), c, "", dev, &r)
		if err != nil || strings.Count(rules, "\n") != 6 || strings.Contains(rules, "100.66.1.7") || strings.Contains(rules, ":7 ") {
			t.Fatalf("unexpected grant %q %v", rules, err)
		}
		if got := r.summary(err, now); got != "exit_node=online\nconnection=direct\nlast_handshake=24s\npolicy=verified\nrestricted_peers=1" {
			t.Fatal(got)
		}
		*flag = false
	}
	for i := range other.Addresses {
		s.Peers[1].Addresses = other.Addresses[i : i+1]
		dev.Peers[1].AllowedIPs = s.Peers[1].Addresses
		var report policyReport
		rules, err := evaluate(t.Context(), c, "", dev, &report)
		if err != nil || report.skipped != 1 || strings.Count(rules, "\n") != 6 ||
			strings.Contains(rules, other.Addresses[i].Addr().String()+" ") {
			t.Fatalf("single-stack peer affected grants: %v %q", err, rules)
		}
		dev.Peers[1].AllowedIPs = nil
		if rules, err := current(t.Context(), c, "", dev); err == nil || rules != "" {
			t.Fatal("missing single-stack host route accepted")
		}
	}
	s.Peers[1] = other
	dev.Peers[1].AllowedIPs = other.Addresses
	dev.Peers[0].Endpoint = netip.MustParseAddrPort("127.0.0.1:1234")
	prefs.ShieldsUp = true
	r := policyReport{}
	rules, err := evaluate(t.Context(), c, "", dev, &r)
	if err != nil || rules != "" || r.path != "bridge" || !strings.Contains(r.summary(err, now), "policy=shields_up") {
		t.Fatal(r, rules, err)
	}
	prefs.ShieldsUp = false
	s.Peers[1].IsJailed = true
	dev.Peers[1].PublicKey = key.NewNode().Public()
	if rules, err := current(t.Context(), c, "", dev); err == nil || rules != "" {
		t.Fatal("route mismatch accepted")
	}
	st.ExitNodeStatus = nil
	r = policyReport{}
	if rules, err := evaluate(t.Context(), c, "", dev, &r); err == nil || rules != "" || r.exit != "none" {
		t.Fatal("missing exit accepted")
	}
}

func TestDuplicateGrants(t *testing.T) {
	s := alphaFixture()
	now := time.Now()
	k := s.Peers[0].Key.String()
	expected, err := grants(&s, k, false, now)
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 400; i++ {
		s.PacketFilterRules = append(s.PacketFilterRules, s.PacketFilterRules[0])
	}
	if rules, err := grants(&s, k, false, now); err != nil || rules != expected {
		t.Fatalf("duplicate grants: %v (%d bytes)", err, len(rules))
	}
	for i := 2; i < len(s.PacketFilterRules); i++ {
		s.PacketFilterRules[i].DstPorts = []tailcfg.NetPortRange{{IP: "*", Ports: tailcfg.PortRange{First: uint16(i), Last: uint16(i)}}}
	}
	if rules, err := grants(&s, k, false, now); err == nil || rules != "" {
		t.Fatal("oversize filter accepted")
	}
}

func TestExchangePackages(t *testing.T) {
	d := t.TempDir()
	old, next := d+"/tswg", d+"/tswg.previous"
	if err := os.Mkdir(old, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(old+"/original", nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := exchangePackages(d); err == nil {
		t.Fatal("missing candidate")
	}
	if err := os.Mkdir(next, 0700); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{next, old} {
		if err := exchangePackages(d); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(want + "/original"); err != nil {
			t.Fatal(err)
		}
	}
}
