# Test script for tests/compose-stack.nix. `nuc` and `client` are the test
# driver's machines; the addresses and ENV_RESTARTS are defined by the Nix
# file in front of it.

import json
import time


def containers(project):
    """{container name: (id, pid)} for the running containers of `project`."""
    out = nuc.succeed(
        f"docker ps -q --filter label=com.docker.compose.project={project}"
        " | xargs -r docker inspect -f '{{.Name}} {{.Id}} {{.State.Pid}}'"
    )
    return {n.lstrip("/"): (i, p) for n, i, p in (l.split() for l in out.splitlines())}


def wait_running(name):
    """Wait for container `name` to be running, not between restarts."""
    nuc.wait_until_succeeds(
        f"test \"$(docker inspect -f '{{{{.State.Running}}}} {{{{.State.Restarting}}}}' {name})\" = 'true false'",
        timeout=60,
    )


def curl(url):
    """curl's exit code fetching `url` from the client: 0 answered, 7
    refused, 28 timed out."""
    return client.execute(f"curl -s -o /dev/null --max-time 5 '{url}'")[0]


def listening(port, proto="t"):
    """The addresses the nuc listens on for `port`, TCP or (proto="u") UDP."""
    out = nuc.succeed(f"ss -Hln{proto} 'sport = :{port}'")
    return sorted({line.split()[3].rsplit(":", 1)[0] for line in out.splitlines()})


def all_posts():
    """Every post so far, as message text."""
    files = nuc.succeed("ls /tmp/webhook | grep '[.]json$' || true").split()
    return [json.loads(nuc.succeed(f"cat /tmp/webhook/{f}"))["content"] for f in files]


def crash_posts(name):
    """The posts so far about container `name` crashing, as message text."""
    return [p for p in all_posts() if f"{name} crashed" in p]


def failure_posts(unit):
    """The posts so far saying `unit` failed."""
    return [p for p in all_posts() if f"{unit} failed" in p]


def kill(name):
    """Kill container `name`'s process as a crash would, and wait for Docker
    to restart it. Not `docker kill`, which Docker counts as stopping it on
    purpose, and does not restart."""
    nuc.succeed(f"kill -KILL $(docker inspect -f '{{{{.State.Pid}}}}' {name})")
    wait_running(name)


def switch(name):
    """Switch to specialisation `name`, or back to the host with None."""
    top = "/run/booted-system" + (f"/specialisation/{name}" if name else "")
    nuc.succeed(f"{top}/bin/switch-to-configuration test")


start_all()

with subtest("stacks start at boot and stay active"):
    nuc.wait_for_unit("stack-fixture.service")
    nuc.wait_for_unit("stack-other.service")
    assert containers("fixture"), "fixture runs no container"
    nuc.succeed("systemctl is-active stack-fixture.service")
    # Not started at boot.
    nuc.fail("systemctl is-active stack-unbound.service")

with subtest("a stack whose first start fails, then recovers, ends active (#227)"):
    # As Minecraft at boot on 2026-12-26: the first run exits, Docker restarts
    # it, and the unit must not stay failed or post.
    nuc.wait_for_unit("stack-flaky.service", timeout=180)
    assert int(nuc.succeed("docker inspect -f '{{.RestartCount}}' flaky-web-1").strip()) >= 1
    assert failure_posts("stack-flaky.service") == []
    # Its first run died while the unit was starting, which the watcher
    # leaves alone.
    assert crash_posts("flaky-web-1") == []

with subtest("a stack that keeps failing still fails, and posts"):
    nuc.fail("systemctl start stack-broken.service")
    nuc.succeed("systemctl is-failed stack-broken.service")
    nuc.wait_until_succeeds(
        "ls /tmp/webhook/*.json | xargs grep -l 'stack-broken.service failed'", timeout=60
    )
    # Its container would go on restarting under `unless-stopped`.
    nuc.succeed("docker rm -f broken-web-1")

with subtest("a start that fails without exiting is restarted, and the stack ends active (#239)"):
    check = "stack-hung-start-check"
    # Control: with the check off, the second run stays stuck.
    nuc.succeed(f"systemctl stop {check}.timer")
    nuc.succeed("systemctl start --no-block stack-hung.service")
    nuc.wait_until_succeeds("docker logs hung-web-1 2>&1 | grep 'Failed to start'", timeout=60)
    time.sleep(45)
    runs = "docker exec hung-web-1 wc -l /state/runs"
    assert nuc.succeed(runs).split()[0] == "2"
    assert nuc.succeed("docker inspect -f '{{.State.Health.Status}}' hung-web-1").strip() == "starting"
    nuc.fail("systemctl is-active stack-hung.service")
    nuc.succeed(f"systemctl start {check}.timer")
    nuc.wait_until_succeeds("systemctl is-active stack-hung.service", timeout=180)
    nuc.wait_for_unit("stack-hung-watch.service")
    print(nuc.succeed(f"journalctl -u {check} -u stack-hung -o cat"))
    assert nuc.succeed(runs).split()[0] == "3"
    # Healthy, so it is left alone, though its log still has the line.
    nuc.succeed("docker logs hung-web-1 2>&1 | grep 'Failed to start'")
    before = containers("hung")
    time.sleep(25)
    assert containers("hung") == before, (before, containers("hung"))
    assert failure_posts(f"{check}.service") == []

with subtest("a start that keeps failing is restarted three times, then left alone, and posts once"):
    nuc.succeed("systemctl start --no-block stack-hopeless.service")
    nuc.wait_until_succeeds(
        "journalctl -u stack-hopeless-start-check -o cat | grep 'after 3 restarts'", timeout=240
    )
    nuc.wait_until_succeeds(
        "grep -l 'stack-hopeless-start-check.service failed' /tmp/webhook/*.json", timeout=60
    )
    before = containers("hopeless")
    time.sleep(25)
    assert containers("hopeless") == before, (before, containers("hopeless"))
    restarts = nuc.succeed("journalctl -u stack-hopeless-start-check -o cat | grep -c 'restarting it'")
    assert restarts.strip() == "3", restarts
    assert len(failure_posts("stack-hopeless-start-check.service")) == 1
    nuc.succeed("systemctl stop stack-hopeless.service stack-hopeless-start-check.timer")
    nuc.succeed("docker rm -f hopeless-web-1")

with subtest("files land in /etc/stacks, and .env is not in the store"):
    nuc.succeed("test -f /etc/stacks/fixture/compose.yml")
    nuc.succeed("test -f /etc/stacks/fixture/override.yml")
    env = nuc.succeed("readlink -f /etc/stacks/fixture/.env").strip()
    print(f".env -> {env}")
    assert env == "/run/secrets/fixture-env", env
    out = nuc.succeed("docker exec fixture-web-1 env")
    assert "GREETING=one" in out, out

with subtest("the env secret restarts its stack when it changes"):
    print(f"restartUnits: {ENV_RESTARTS}")
    assert "stack-fixture.service" in ENV_RESTARTS, ENV_RESTARTS

with subtest("containers sit in the stack's slice, restarting unless stopped"):
    out = nuc.succeed(
        "docker inspect -f '{{.HostConfig.CgroupParent}} {{.HostConfig.RestartPolicy.Name}}' fixture-web-1"
    ).split()
    print(f"cgroup parent, restart policy: {out}")
    assert out == ["stack-fixture.slice", "unless-stopped"], out
    pid = containers("fixture")["fixture-web-1"][1]
    cgroup = nuc.succeed(f"cat /proc/{pid}/cgroup").strip()
    print(f"cgroup: {cgroup}")
    assert "/stack-fixture.slice/" in cgroup, cgroup

with subtest("MemoryMax reaches the containers"):
    slice_dir = nuc.succeed("systemctl show -P ControlGroup stack-fixture.slice").strip()
    limit = nuc.succeed(f"cat /sys/fs/cgroup{slice_dir}/memory.max").strip()
    print(f"{slice_dir} memory.max: {limit}")
    assert limit == str(64 * 1024 * 1024), limit
    # tail keeps a line with no end in memory: 200 MB of it.
    code = nuc.execute("docker exec fixture-web-1 sh -c 'head -c 200m /dev/zero | tail > /dev/null'")[0]
    events = nuc.succeed(f"cat /sys/fs/cgroup{slice_dir}/memory.events")
    print(f"exit {code}; {events}")
    assert code != 0, code
    assert int(dict(l.split() for l in events.splitlines())["oom_kill"]) >= 1, events
    # The kernel picks what to kill in the slice, sometimes the web server
    # too; Docker then restarts the container.
    wait_running("fixture-web-1")

with subtest("a Docker restart leaves stacks up and their containers running"):
    before = containers("fixture")
    nuc.succeed("systemctl restart docker.service")
    nuc.wait_until_succeeds("docker info >/dev/null", timeout=60)
    nuc.succeed("systemctl is-active stack-fixture.service")
    after = containers("fixture")
    print(f"{before} -> {after}")
    assert after == before, (before, after)

with subtest("editing one stack restarts only that stack"):
    fixture, other = containers("fixture"), containers("other")
    switch("changed")
    nuc.wait_for_unit("stack-fixture.service")
    print(f"fixture {fixture} -> {containers('fixture')}; other {other} -> {containers('other')}")
    assert containers("fixture") != fixture
    assert containers("other") == other
    assert "EXTRA=two" in nuc.succeed("docker exec fixture-web-1 env")
    switch(None)
    nuc.wait_for_unit("stack-fixture.service")

with subtest("a change to the unit alone leaves the containers running"):
    fixture = containers("fixture")
    switch("unitOnly")
    nuc.succeed("systemctl is-active stack-fixture.service")
    print(f"fixture {fixture} -> {containers('fixture')}")
    assert containers("fixture") == fixture
    switch(None)

with subtest("a switch that changes Docker and the stack together succeeds"):
    fixture = containers("fixture")
    switch("dockerAndUnit")
    nuc.succeed("systemctl is-active stack-fixture.service docker.service")
    print(f"fixture {fixture} -> {containers('fixture')}")
    assert containers("fixture") == fixture
    switch(None)
    nuc.wait_until_succeeds("docker info >/dev/null", timeout=60)

with subtest("a changed secret reaches the container on reload"):
    # What sops-nix does when the secret's content changes: rewrite the file,
    # then (restartUnits, which a unit that reloads takes as a reload) reload.
    nuc.succeed("printf 'GREETING=two\\n' > /run/secrets/fixture-env")
    nuc.succeed("systemctl reload stack-fixture.service")
    out = nuc.succeed("docker exec fixture-web-1 env")
    assert "GREETING=two" in out, out
    nuc.succeed("printf 'GREETING=one\\n' > /run/secrets/fixture-env")
    nuc.succeed("systemctl reload stack-fixture.service")

with subtest("removing a stack stops it and takes its containers down"):
    switch("withoutOther")
    nuc.fail("systemctl is-active stack-other.service")
    left = nuc.succeed("docker ps -aq --filter label=com.docker.compose.project=other").strip()
    assert left == "", left
    switch(None)
    nuc.wait_for_unit("stack-other.service")

with subtest("the client reaches the declared port over IPv4, and it is logged"):
    nuc.wait_for_unit("stack-fixture.service")
    assert curl(f"http://{NUC}:8081/hostname") == 0
    nuc.wait_until_succeeds(
        f"journalctl -k --grep 'stack-port accept 8081/tcp' | grep -q 'SRC={CLIENT} '", timeout=30
    )

with subtest("a declared UDP port gets through, and is logged"):
    assert listening(8084, "u") == ["0.0.0.0"], listening(8084, "u")
    client.succeed(f"echo hi > /dev/udp/{NUC}/8084")
    nuc.wait_until_succeeds(
        f"journalctl -k --grep 'stack-port accept 8084/udp' | grep -q 'SRC={CLIENT} '", timeout=30
    )

with subtest("a declared port is not open over IPv6"):
    # Docker publishes it on [::] through docker-proxy, a host process; the
    # firewall's input rules must not open it (ADR 0006: IPv4 only).
    assert "[::]" in listening(8081), listening(8081)
    code = curl(f"http://[{NUC6}]:8081/hostname")
    print(f"8081 over IPv6: curl exits {code}")
    assert code == 28, code

with subtest("an undeclared port with no address binds loopback, and times out"):
    assert listening(8082) == ["127.0.0.1"], listening(8082)
    codes = curl(f"http://{NUC}:8082/"), curl(f"http://[{NUC6}]:8082/")
    print(f"8082 over IPv4, IPv6: curl exits {codes}")
    assert codes == (28, 28), codes

with subtest("an undeclared 0.0.0.0 port is dropped by the firewall, and logged"):
    assert listening(8083) == ["0.0.0.0"], listening(8083)
    assert curl(f"http://{NUC}:8083/") == 28
    # Logged after Docker's redirect, so the port shown is the container's.
    nuc.wait_until_succeeds(f"journalctl -k --grep 'stack-port drop' | grep -q 'SRC={CLIENT} '", timeout=30)

with subtest("a declared port that does not bind fails the unit"):
    nuc.fail("systemctl start stack-unbound.service")
    nuc.succeed("systemctl is-failed stack-unbound.service")
    nuc.succeed("journalctl -u stack-unbound.service --grep '8090/tcp'")

with subtest("allowedSources keeps everyone else out"):
    switch("restricted")
    assert curl(f"http://{NUC}:8081/hostname") == 28
    switch(None)
    assert curl(f"http://{NUC}:8081/hostname") == 0

with subtest("a removed stack's port is closed in the firewall"):
    switch("withoutFixture")
    table = nuc.succeed("nft list table inet stack-ports")
    assert "8081" not in table, table
    switch(None)
    nuc.wait_for_unit("stack-fixture.service")

with subtest("control: without default-network-opts, the no-address port binds everywhere"):
    switch("noNetworkDefault")
    nuc.wait_until_succeeds("docker info >/dev/null", timeout=60)
    # A network keeps the address it was created with: recreate it.
    nuc.succeed("systemctl restart stack-fixture.service")
    print(f"8082 listens on {listening(8082)}")
    assert listening(8082) == ["0.0.0.0", "[::]"], listening(8082)
    # The firewall still holds it: undeclared, and over IPv6 never forwarded.
    codes = curl(f"http://{NUC}:8082/"), curl(f"http://[{NUC6}]:8082/")
    print(f"8082 over IPv4, IPv6 without the default: curl exits {codes}")
    assert codes == (28, 28), codes
    switch(None)
    nuc.wait_until_succeeds("docker info >/dev/null", timeout=60)
    nuc.succeed("systemctl restart stack-fixture.service")

with subtest("control: without the stack-ports table, the undeclared 0.0.0.0 port is reachable"):
    switch("noStackFirewall")
    assert curl(f"http://{NUC}:8083/") == 0
    switch(None)
    assert curl(f"http://{NUC}:8083/") == 28

with subtest("a crash restarts the container and posts quietly"):
    kill("other-web-1")
    nuc.wait_until_succeeds("grep -l 'other-web-1 crashed' /tmp/webhook/*.json", timeout=60)
    posts = crash_posts("other-web-1")
    print(f"posts: {posts}")
    assert len(posts) == 1, posts
    assert "(exit 137)" in posts[0] and "<@&" not in posts[0], posts[0]

with subtest("a third crash within the window pings, once"):
    kill("other-web-1")
    kill("other-web-1")
    nuc.wait_until_succeeds("test $(grep -l 'other-web-1 crashed' /tmp/webhook/*.json | wc -l) -ge 2", timeout=60)
    kill("other-web-1")
    time.sleep(10)
    posts = crash_posts("other-web-1")
    print(f"posts: {posts}")
    assert len(posts) == 2, posts
    assert posts[1].startswith(f"<@&{ROLE}>") and "3 times in 10 min" in posts[1], posts[1]

with subtest("stopping a stack is not a crash"):
    nuc.succeed("systemctl stop stack-other.service")
    nuc.succeed("systemctl start stack-other.service")
    nuc.succeed("systemctl is-active stack-other-watch.service")
    time.sleep(10)
    assert len(crash_posts("other-web-1")) == 2, crash_posts("other-web-1")

with subtest("the watcher survives a Docker restart"):
    # A fresh window, so the next crash posts again.
    nuc.succeed("rm /var/lib/stack-watch/other/other-web-1*")
    nrestarts = "systemctl show -P NRestarts stack-other-watch.service"
    waits = "journalctl -u stack-other-watch.service -o cat | grep -c 'waiting for Docker'"
    restarts = int(nuc.succeed(nrestarts))
    waited = int(nuc.succeed(f"{waits} || true"))
    nuc.succeed("systemctl restart docker.service")
    nuc.wait_until_succeeds("docker info >/dev/null", timeout=60)
    # It waits for Docker rather than exiting, so systemd never restarts it:
    # a restart is a failure, and one during a switch fails the deploy (#143).
    # Either outcome ends the wait; the assertion tells them apart.
    nuc.wait_until_succeeds(
        f"test $({waits}) -gt {waited} || test $({nrestarts}) -gt {restarts}",
        timeout=60,
    )
    time.sleep(5)
    after = int(nuc.succeed(nrestarts))
    assert after == restarts, (restarts, after)
    nuc.succeed("systemctl is-active stack-other-watch.service")
    kill("other-web-1")
    nuc.wait_until_succeeds("test $(grep -l 'other-web-1 crashed' /tmp/webhook/*.json | wc -l) -ge 3", timeout=60)
    posts = crash_posts("other-web-1")
    assert len(posts) == 3 and "<@&" not in posts[2], posts
