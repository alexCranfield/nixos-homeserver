# Test script for tests/tailscale.nix. `nuc`, `client` and `headscale` are the
# test driver's machines; LAN_IP, SNAKEOIL_KEY and GRAFANA_PASSWORD are defined
# by the Nix file in front of this script.
#
# LAN: local area network. DNS: Domain Name System. TCP: Transmission Control
# Protocol. API: application programming interface. CI: continuous integration.
import json
import re

# `-n`: never read stdin, or ssh swallows the driver's next line (base-ssh.nix).
SSH = "ssh -n -i key -o StrictHostKeyChecking=no -o BatchMode=yes"


# A peer API request that needs debug access. HTTP: Hypertext Transfer
# Protocol.
PEERAPI_DEBUG = "curl -s -w ' %{{http_code}}' http://{ip}:{port}/v0/goroutines"


def open_ports(out):
    return sorted(int(p) for p in re.findall(r"^(\d+)/tcp\s+open\b", out, re.M))


start_all()
headscale.wait_for_unit("headscale.service")
headscale.wait_for_open_port(443)
# Port 443 is nginx; the headscale command talks to the daemon over its own
# socket, which can come up later. On CI's slower runners it had not, and the
# command gave up (#103). Wait until the command works.
headscale.wait_until_succeeds("headscale users list", timeout=120)
headscale.succeed("headscale users create test")


def set_policy(acls):
    # Headscale's form of the tailnet's access policy (HuJSON, JSON (JavaScript
    # Object Notation) with comments; plain JSON here). `test@` is the user every device belongs to,
    # as Alex's devices belong to him.
    policy = json.dumps({"tagOwners": {"tag:server": ["test@"]}, "acls": acls})
    headscale.succeed(f"printf %s '{policy}' > /tmp/policy.json")
    headscale.succeed("headscale policy set -f /tmp/policy.json")


# Tailscale's default rule, every device to every other, plus the tag's owner:
# the tailnet after the tag is created, before the runbook's rules replace
# the default.
set_policy([{"action": "accept", "src": ["*"], "dst": ["*:*"]}])


def new_key(tags=""):
    # Single use, like the real tagged key: not --reusable.
    return headscale.succeed(f"headscale preauthkeys -u 1 create {tags}").strip()


def join_report():
    """What a failed join reports, in the few lines CI keeps of a failed
    test's log: the nuc's side of each login and register, and any link change
    that closed its connections. Headscale's `elapsed` for a register is not
    left out by mistake: it runs 30 s and more even when the nuc has its answer
    in a tenth of a second. Nothing here may raise."""
    return nuc.execute(
        "journalctl -u tailscaled -u tailscaled-autoconnect -o short-monotonic --no-pager"
        " | grep -E 'LoginInteractive|RegisterReq|authkey|auth key|link change|State =|tailscaled-autoconnect'"
        " | tail -n 15"
    )[1].strip() or "no tailscaled log"


TAILNET_TARGETS = "/run/dns-tailnet/targets.json"

with subtest("the tailnet probe has no target before the nuc joins"):
    # The unit writing the probe's target runs on a timer from boot; until
    # tailscaled has an address, the file lists no target and the probe has
    # nothing to ask (#225).
    nuc.wait_until_succeeds(f"test -f {TAILNET_TARGETS}", timeout=180)
    assert json.loads(nuc.succeed(f"cat {TAILNET_TARGETS}")) == [], nuc.succeed(f"cat {TAILNET_TARGETS}")

with subtest("the nuc joins the tailnet from its auth key file"):
    nuc.wait_for_unit("tailscaled.service")
    # Join once the nuc has finished booting. On CI a join during the boot
    # failed: tailscaled closed its connections "due to link change", logged in
    # again with a new node key, and the single-use key, already spent by the
    # first register, was refused: "authkey already used" (#184).
    nuc.wait_for_unit("multi-user.target")
    nuc.succeed("install -m 600 /dev/null /run/ts-authkey")
    nuc.succeed(f"printf %s '{new_key('--tags tag:server')}' > /run/ts-authkey")
    # Started only now that the key exists, as on the real machine, where sops
    # writes the file before the unit starts (tests/tailscale.nix, #103).
    rc, _ = nuc.execute("systemctl start tailscaled-autoconnect.service")
    assert rc == 0, join_report()
    NUC_TS_IP = nuc.succeed("tailscale ip -4").strip()
    print(f"nuc's tailnet address: {NUC_TS_IP}")
    assert NUC_TS_IP.startswith("100."), NUC_TS_IP
    tags = json.loads(nuc.succeed("tailscale status --json"))["Self"].get("Tags")
    print(f"nuc's tags: {tags}")
    assert tags == ["tag:server"], tags

with subtest("the nuc keeps its own DNS, runs no Tailscale SSH and refuses Taildrop"):
    prefs = json.loads(nuc.succeed("tailscale debug prefs"))
    print(f"CorpDNS: {prefs['CorpDNS']}, RunSSH: {prefs['RunSSH']}")
    assert prefs["CorpDNS"] is False, prefs["CorpDNS"]
    # Tailscale SSH would answer port 22 inside tailscaled, like the peer API
    # below: around both sshd's key-only rules and the firewall.
    assert prefs["RunSSH"] is False, prefs["RunSSH"]
    # Taildrop refuses incoming files (disableTaildrop). Read from the running
    # daemon's environment, not the unit file, so a restart that dropped it
    # would show.
    pid = nuc.succeed("systemctl show -p MainPID --value tailscaled").strip()
    env = nuc.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ")
    assert "TS_DISABLE_TAILDROP=true" in env.split("\n"), env

with subtest("the client, on another network, cannot reach the nuc's LAN address"):
    client.wait_for_unit("tailscaled.service")
    # Control: the address answers from the LAN, so the failure below is the
    # missing route, not a broken ping.
    headscale.succeed(f"ping -c 1 -W 2 {LAN_IP}")
    client.fail(f"ping -c 1 -W 2 {LAN_IP}")
    client.succeed(
        f"tailscale up --login-server https://headscale --auth-key '{new_key()}'"
    )
    client.succeed(f"install -m 600 {SNAKEOIL_KEY} key")
    # Control for CorpDNS above: without the flag, Tailscale takes over DNS.
    client_prefs = json.loads(client.succeed("tailscale debug prefs"))
    assert client_prefs["CorpDNS"] is True, client_prefs["CorpDNS"]

with subtest("both auth keys are single-use, and spent"):
    keys = json.loads(headscale.succeed("headscale preauthkeys list -o json"))
    print(keys)
    assert len(keys) == 2, keys
    # The JSON leaves out fields that are false.
    assert not any(k.get("reusable", False) for k in keys), keys
    assert all(k.get("used", False) for k in keys), keys

with subtest("ops logs in over the tailnet by the nuc's MagicDNS name"):
    client.wait_until_succeeds("getent hosts nuc.tailnet", timeout=60)
    client.wait_until_succeeds(f"{SSH} ops@nuc.tailnet true", timeout=60)
    # SSH_CONNECTION is "<client ip> <port> <server ip> <port>": the nuc saw
    # the login arrive on its tailnet address.
    conn = client.succeed(f"{SSH} ops@nuc.tailnet 'echo $SSH_CONNECTION'").split()
    print(f"SSH_CONNECTION: {conn}")
    assert conn[2] == NUC_TS_IP, conn

with subtest("a full TCP scan over the tailnet finds SSH, DNS, the peer API and Serve"):
    nuc.wait_for_open_port(8080)
    # Grafana, published on the tailnet by Tailscale Serve (#25). Like the peer
    # API, Serve answers inside tailscaled, so the firewall never sees it;
    # unlike the peer API, the access policy does limit it (below).
    nuc.wait_for_unit("tailscale-serve-grafana.service")
    nuc.wait_for_open_port(3000)
    # tailscaled's peer API (Taildrop and similar), on a random port on the
    # tailnet address. tailscaled answers it inside its own network stack, so
    # the nuc's firewall never sees those packets and cannot close it (nor can
    # the access policy, below). Found by this scan.
    listeners = nuc.succeed(f"ss -ltnpH src {NUC_TS_IP}")
    print(listeners)
    tailscaled_ports = [
        int(line.split()[3].rsplit(":", 1)[1])
        for line in listeners.splitlines()
        if "tailscaled" in line
    ]
    # Serve's port shows here too: tailscaled also listens on the address
    # itself for the nuc's own connections to it.
    assert 3000 in tailscaled_ports, listeners
    peerapi = [p for p in tailscaled_ports if p != 3000]
    assert len(peerapi) == 1, listeners
    PEERAPI = peerapi[0]
    # Alone a scan takes about 2.5 minutes. On CI runners a dropped probe
    # once missed the peer API port (#109's first run), so the scan is
    # repeated, up to three times, until one scan finds exactly SSH, DNS
    # (redirected to Blocky since #225), the peer API and Serve. Any other
    # port, in any scan, fails the test at once. Three
    # stalled scans (10 minutes each, no ports reported) still fail well
    # within the test's one-hour limit.
    expected = {22, 53, PEERAPI, 3000}
    for attempt in range(1, 4):
        out = client.succeed(
            f"nmap -Pn -p- -T4 --max-retries 1 --host-timeout 10m {NUC_TS_IP}"
        )
        print(out)
        found = set(open_ports(out))
        assert found <= expected, f"unexpected open ports: {sorted(found - expected)}"
        if found == expected:
            break
        print(f"scan {attempt} found {sorted(found)}, not all known ports")
    assert found == expected, sorted(found)

def dns_query(ip, name="healthcheck.blocky", tcp=False, extra=""):
    return f"dig {'+tcp ' if tcp else ''}+time=2 +tries=1 {extra} @{ip} {name}"


with subtest("DNS answers the LAN and, through the redirect, the tailnet"):
    # Port 53 on the tailnet reaches Blocky's LAN address through the
    # tailnet-dns table (#225); the access policy, not the firewall, decides
    # who gets that far (below). Checked here, before any policy.
    # `healthcheck.blocky` is answered by Blocky itself, so the answer doesn't
    # depend on Unbound, which has no internet here.
    nuc.wait_for_open_port(53, LAN_IP)
    for tcp in (False, True):
        out = headscale.succeed(dns_query(LAN_IP, tcp=tcp))
        assert "status: NOERROR" in out, out
        out = client.succeed(dns_query(NUC_TS_IP, tcp=tcp))
        print(out)
        assert "status: NOERROR" in out, out
    # Blocky listens on the LAN address alone; the firewall admits 53 on the
    # LAN, on tailscale0 (after the redirect) and on the tenant VMs' taps,
    # for their own Blocky on 10.88.0.1 (ADR 0013).
    rules = nuc.succeed("nft list chain inet nixos-fw input-allow")
    dns_rules = sorted(
        line.strip()
        for line in rules.split("\n")
        if re.search(r"dport (53\b|\{[^}]*\b53\b)", line)
    )
    print(dns_rules)
    assert dns_rules == [
        'iifname "lan0" tcp dport 53 accept',
        'iifname "lan0" udp dport 53 accept',
        # One rule with SSH's port, which only the tailnet reaches.
        'iifname "tailscale0" tcp dport { 22, 53 } accept',
        'iifname "tailscale0" udp dport 53 accept',
        'iifname "vm-tenant-dev" tcp dport 53 accept',
        'iifname "vm-tenant-dev" udp dport 53 accept',
        'iifname "vm-tenant-run" tcp dport 53 accept',
        'iifname "vm-tenant-run" udp dport 53 accept',
    ], dns_rules

with subtest("Grafana answers over the tailnet through Serve"):
    out = client.succeed("curl -fsS http://nuc.tailnet:3000/api/health")
    print(out)
    assert json.loads(out)["database"] == "ok", out
    # A browser's login: Grafana checks the Origin against the Host it was
    # reached by, here the tailnet name through Serve's proxy.
    login = json.dumps({"user": "admin", "password": GRAFANA_PASSWORD})
    status = client.succeed(
        "curl -sS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' "
        f"-H 'Origin: http://nuc.tailnet:3000' -d '{login}' http://nuc.tailnet:3000/login"
    )
    assert status == "200", status
    # Control: a wrong password through the same path is refused.
    bad = json.dumps({"user": "admin", "password": "wrong"})
    status = client.succeed(
        "curl -sS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' "
        f"-H 'Origin: http://nuc.tailnet:3000' -d '{bad}' http://nuc.tailnet:3000/login"
    )
    assert status == "401", status

with subtest("negative control: the scan sees a port opened on tailscale0"):
    nuc.succeed(
        'nft add rule inet nixos-fw input-allow iifname "tailscale0" tcp dport 8080 accept'
    )
    out = client.succeed(f"nmap -Pn -p 22,8080 {NUC_TS_IP}")
    print(out)
    assert open_ports(out) == [22, 8080], open_ports(out)

with subtest("the access policy closes all but SSH and the peer API"):
    CLIENT_TS_IP = client.succeed("tailscale ip -4").strip()
    # Controls: with no policy, the nuc reaches the client, and the client
    # reaches 8080 (opened above), Serve and the peer API.
    nuc.succeed(f"ping -c 1 -W 2 {CLIENT_TS_IP}")
    out = client.succeed(f"nmap -Pn -p 22,3000,8080,{PEERAPI} {NUC_TS_IP}")
    assert open_ports(out) == sorted([22, 3000, 8080, PEERAPI]), open_ports(out)
    PEERAPI_BEFORE_POLICY = " ".join(
        client.succeed(PEERAPI_DEBUG.format(ip=NUC_TS_IP, port=PEERAPI)).split()
    )
    print(f"peer API debug request, before the policy: {PEERAPI_BEFORE_POLICY}")
    # The runbook's rule for the nuc: your devices reach it on TCP 22 only,
    # and nothing names tag:server as a source. Its other rule, your devices
    # to each other, is left out: there is only one such device here, and it
    # never applies to the tagged nuc. The real tailnet's policy is checked
    # at #14.
    set_policy(
        [
            {
                "action": "accept",
                "src": ["test@"],
                "proto": "tcp",
                "dst": ["tag:server:22"],
            }
        ]
    )
    # The ping is dropped by the client's copy of the policy; 8080 by the
    # nuc's, which may arrive a moment later, so wait for that too.
    nuc.wait_until_fails(f"ping -c 1 -W 2 {CLIENT_TS_IP}", timeout=60)
    client.wait_until_succeeds(
        f"nmap -Pn -p 8080 {NUC_TS_IP} | grep -q '^8080/tcp *filtered'", timeout=60
    )
    out = client.succeed(f"nmap -Pn -p 22,3000,8080,{PEERAPI} {NUC_TS_IP}")
    print(out)
    # Serve's 3000 is closed by the policy: share recipients, whom the real
    # policy gives only the game port, never reach Grafana. 8080 is now closed
    # by the policy as well as open in the firewall. The peer API is not:
    # tailscaled lets its connections past the policy on purpose and checks
    # each request itself (net/tstun/wrap.go, "Let peerapi through the
    # filter; its ACLs are handled at L7").
    assert open_ports(out) == sorted([22, PEERAPI]), open_ports(out)
    client.succeed(f"{SSH} ops@nuc.tailnet true")

with subtest("the policy opens Serve when it grants the port"):
    # The real policy's rule for Alex's devices also grants tcp:3000
    # (docs/runbooks/tailscale.md).
    set_policy(
        [
            {
                "action": "accept",
                "src": ["test@"],
                "proto": "tcp",
                "dst": ["tag:server:22,3000"],
            }
        ]
    )
    client.wait_until_succeeds(
        f"nmap -Pn -p 3000 {NUC_TS_IP} | grep -q '^3000/tcp *open'", timeout=60
    )
    client.succeed("curl -fsS -o /dev/null http://nuc.tailnet:3000/api/health")
    # Back to SSH only, as the subtests below expect.
    set_policy(
        [
            {
                "action": "accept",
                "src": ["test@"],
                "proto": "tcp",
                "dst": ["tag:server:22"],
            }
        ]
    )
    client.wait_until_succeeds(
        f"nmap -Pn -p 3000 {NUC_TS_IP} | grep -q '^3000/tcp *filtered'", timeout=60
    )

with subtest("past the policy, the peer API still checks each request"):
    # An HTTP request gets through to tailscaled's own access check, which
    # refuses it. The check is not the policy: debug is off on the nuc (its
    # control server never grants it), so the answer was the same before the
    # policy, as the previous subtest recorded.
    out = client.succeed(PEERAPI_DEBUG.format(ip=NUC_TS_IP, port=PEERAPI))
    print(out)
    assert " ".join(out.split()) == "denied; no debug access 403", out
    assert " ".join(out.split()) == PEERAPI_BEFORE_POLICY, PEERAPI_BEFORE_POLICY

with subtest("SSH is open on tailscale0 only"):
    rules = nuc.succeed("nft list chain inet nixos-fw input-allow")
    print(rules)
    # Also catches 22 inside a set, `tcp dport { 22, 80 }`, which NixOS
    # writes when an interface opens more than one port.
    ssh_rules = sorted(
        line.strip()
        for line in rules.split("\n")
        if re.search(r"dport (22\b|\{[^}]*\b22\b)", line)
    )
    # 53 is the redirected DNS (#225).
    assert ssh_rules == ['iifname "tailscale0" tcp dport { 22, 53 } accept'], ssh_rules
    # No LAN fallback since #14: sshd listens, but the LAN cannot reach it.
    out = headscale.succeed(f"nmap -Pn -p 22 {LAN_IP}")
    print(out)
    assert re.search(r"^22/tcp\s+filtered\b", out, re.M), out

with subtest("stopping the Serve unit removes the port"):
    # Serve's configuration lives in tailscaled's state, so a unit that only
    # set it would leave it behind when removed from the configuration.
    # Stopping the unit takes it back. Checked from the client, so through
    # Serve: the nuc's own connections to its tailnet address never reach
    # tailscaled. The policy grants 3000 again for this.
    set_policy(
        [
            {
                "action": "accept",
                "src": ["test@"],
                "proto": "tcp",
                "dst": ["tag:server:22,3000"],
            }
        ]
    )
    url = "http://nuc.tailnet:3000/api/health"
    client.wait_until_succeeds(f"curl -fsS -m 5 -o /dev/null {url}", timeout=60)
    assert ":3000" in nuc.succeed("tailscale serve status")
    nuc.succeed("systemctl stop tailscale-serve-grafana.service")
    status = nuc.succeed("tailscale serve status 2>&1 || true")
    print(status)
    assert ":3000" not in status, status
    client.fail(f"curl -fsS -m 5 -o /dev/null {url}")
    # Control: started again, it answers again.
    nuc.succeed("systemctl start tailscale-serve-grafana.service")
    client.wait_until_succeeds(f"curl -fsS -m 5 -o /dev/null {url}", timeout=60)


# DNS over the tailnet, ticket #225. The policy so far grants test@ TCP 22
# and 3000.
def policy_ports(tcp_ports, dns):
    acls = [
        {
            "action": "accept",
            "src": ["test@"],
            "proto": "tcp",
            "dst": [f"tag:server:{tcp_ports}"],
        }
    ]
    if dns:
        # No proto: UDP and TCP, as the runbook's udp:53 and tcp:53.
        acls.append({"action": "accept", "src": ["test@"], "dst": ["tag:server:53"]})
    set_policy(acls)


with subtest("a policy without port 53 closes DNS over the tailnet"):
    # As for a share recipient, who gets the game port alone.
    policy_ports("22,25565", dns=False)
    client.wait_until_fails(dns_query(NUC_TS_IP), timeout=60)
    for tcp in (False, True):
        status, out = client.execute(dns_query(NUC_TS_IP, tcp=tcp))
        print(out)
        # dig exits 9 when no server answers.
        assert status == 9, (status, out)

with subtest("a policy granting port 53 gets Blocky's answers over the tailnet"):
    policy_ports("22,25565", dns=True)
    # Waits on a declared name, not healthcheck.blocky: Blocky answers that one
    # before it looks up who is asking, and a client's first real lookup waits
    # for that name.
    client.wait_until_succeeds(dns_query(NUC_TS_IP, "tailnet-check.home.arpa"), timeout=60)
    for tcp in (False, True):
        out = client.succeed(dns_query(NUC_TS_IP, "tailnet-check.home.arpa", tcp, "+short")).split()
        assert out == ["192.0.2.53"], out
        out = client.succeed(dns_query(NUC_TS_IP, "ad.test", tcp, "+short")).split()
        assert out == ["0.0.0.0"], out


def tailnet_name_of(ip):
    # What Tailscale's own resolver calls an address, asked on the nuc.
    out = nuc.succeed(f"dig +short +time=3 -x {ip} @100.100.100.100").strip()
    assert out, f"no name for {ip}"
    return out.rstrip(".")


with subtest("the query log names tailnet clients"):
    CLIENT_NAME = tailnet_name_of(CLIENT_TS_IP)
    print(f"client's tailnet name: {CLIENT_NAME}")
    nuc.wait_until_succeeds(
        "sudo -u postgres psql -At blocky -c "
        "\"select 1 from log_entries where question_name like 'tailnet-check.home.arpa%'\" | grep -qx 1",
        timeout=120,
    )
    rows = nuc.succeed(
        "sudo -u postgres psql -At blocky -c "
        "\"select distinct client_ip, client_name from log_entries where question_name like 'tailnet-check.home.arpa%'\""
    ).split()
    print(rows)
    assert rows == [f"{CLIENT_TS_IP}|{CLIENT_NAME}"], rows

with subtest("clients cannot read tailnet names through Blocky"):
    # Control: the name exists, from the nuc's own Tailscale resolver.
    nuc_name = tailnet_name_of(NUC_TS_IP)
    for ip in (NUC_TS_IP, CLIENT_TS_IP):
        status, out = client.execute(dns_query(NUC_TS_IP, extra=f"-x {ip}", name=""))
        print(out)
        # An answer came back (not a timeout), and it names nothing.
        assert status == 0, (status, out)
        assert "ANSWER SECTION" not in out, out
        assert nuc_name not in out, out

with subtest("dns-watch labels tailnet clients by name"):
    client.succeed(dns_query(NUC_TS_IP, "threat.test", extra="+short"))
    metric = f'homeserver_dns_threat_blocks{{client="{CLIENT_NAME}",domain="threat.test"}}'
    nuc.wait_until_succeeds(
        f"grep -F '{metric}' /var/lib/prometheus-node-exporter-text/dns-watch.prom", timeout=180
    )


def prom_value(query):
    out = nuc.succeed(
        f"curl -sfG --data-urlencode 'query={query}' http://127.0.0.1:9090/api/v1/query"
    )
    result = json.loads(out)["data"]["result"]
    return [r["value"][1] for r in result]


def wait_prom(query, want, timeout=600):
    def check(_):
        got = prom_value(query)
        print(f"{query} = {got}")
        return got == [want]

    retry(check, timeout_seconds=timeout)


with subtest("the tailnet path is probed"):
    # The timer runs every minute.
    nuc.wait_until_succeeds(f"grep -q nuc-tailnet {TAILNET_TARGETS}", timeout=120)
    targets = json.loads(nuc.succeed(f"cat {TAILNET_TARGETS}"))
    assert targets == [{"targets": [NUC_TS_IP], "labels": {"server": "nuc-tailnet"}}], targets
    wait_prom('probe_success{job="dns_resolve",server="nuc-tailnet"}', "1")
    wait_prom('probe_success{job="dns_blocked",server="nuc-tailnet"}', "1")
    # Negative control: without the output chain the probe's lookups to the
    # nuc's own tailnet address reach nothing.
    nuc.succeed("nft delete chain ip tailnet-dns output")
    wait_prom('probe_success{job="dns_resolve",server="nuc-tailnet"}', "0")
