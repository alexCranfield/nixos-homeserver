# Check for #239: when a stack's failed start is restarted, and when it is
# left alone (modules/containers/stack-start-check.sh), without a VM (virtual
# machine).
#
# The script runs against stand-ins: `docker` answers from files the case
# writes and records each restart, and `systemctl` likewise. Each case is a
# list of runs of the script, one a minute on the host; `state` is what
# `docker inspect` says, `unit` what the stack's unit is, and `log` what the
# container's current run has logged. tests/compose-stack.py covers the real
# Docker.
{ pkgs }:
let
  inherit (pkgs) lib;
  stub = name: text: pkgs.writeShellScriptBin name text;
  stubs = [
    (stub "docker" ''
      case $1 in
        inspect) [ -s "$WORK/state" ] || exit 1; cat "$WORK/state" ;;
        # Only this run's log: the script must ask from the container's start.
        logs)
          [[ "$*" == *"--since 2027-01-02T15:49:08.889755266Z"* ]] || { echo "logs: $*" >&2; exit 1; }
          # On stderr, as the JVM's (Java virtual machine's) own can be, and
          # long after the match, so a reader that stops early is caught.
          { cat "$WORK/log"; yes 'a line' | head -n 20000; } >&2
          ;;
        restart) echo "restart ''${*: -1}" >> "$WORK/actions" ;;
        *) exit 1 ;;
      esac
    '')
    (stub "systemctl" ''
      case $1 in
        show) cat "$WORK/unit" ;;
        start) echo "start $2" >> "$WORK/actions" ;;
        *) exit 1 ;;
      esac
    '')
  ];

  failed = "[15:49:33] [main/ERROR] [minecraft/Main]: Failed to start the minecraft server";
  loading = "[15:49:26] [main/WARN] [mixin/]: loading";
  run =
    {
      state ? "running starting",
      log ? failed,
      unit ? "activating",
      exit ? 0,
    }:
    {
      inherit
        state
        log
        unit
        exit
        ;
    };
  hung = run { };
  healthy = {
    state = "running healthy";
  };

  # runs: the script's runs, in order; expected: the actions they take.
  cases = [
    {
      name = "a failed start is restarted";
      runs = [ hung ];
      expected = "restart game-server-1";
    }
    {
      name = "a failed start that has become unhealthy is restarted";
      runs = [ (run { state = "running unhealthy"; }) ];
      expected = "restart game-server-1";
    }
    {
      name = "a slow start is left alone";
      runs = lib.replicate 5 (run {
        log = loading;
      });
      expected = "";
    }
    {
      name = "a healthy container is left alone, whatever its log says";
      runs = [ (run healthy) ];
      expected = "";
    }
    {
      name = "a stopped container is left alone";
      runs = [ (run { state = "exited starting"; }) ];
      expected = "";
    }
    {
      name = "no container, or no Docker: nothing to do";
      runs = [ (run { state = ""; }) ];
      expected = "";
    }
    # The run that gives up fails, which posts; the later ones are quiet.
    {
      name = "three restarts, then it gives up, once";
      runs = [
        hung
        hung
        hung
        (run { exit = 1; })
        hung
        hung
      ];
      expected = "restart game-server-1 restart game-server-1 restart game-server-1";
    }
    {
      name = "a good start resets the count";
      runs = [
        hung
        hung
        hung
        (run (healthy // { unit = "active"; }))
        hung
      ];
      expected = lib.concatStringsSep " " (lib.replicate 4 "restart game-server-1");
    }
    {
      name = "the stack's failed unit is started once its container is healthy";
      runs = [
        hung
        (run (healthy // { unit = "failed"; }))
        (run (healthy // { unit = "failed"; }))
      ];
      expected = "restart game-server-1 start stack-game.service";
    }
    # Its `up` may still fail on having seen the restart.
    {
      name = "a unit still starting is waited for";
      runs = [
        hung
        (run healthy)
        (run (healthy // { unit = "failed"; }))
      ];
      expected = "restart game-server-1 start stack-game.service";
    }
    {
      name = "a unit that failed for another reason is not started";
      runs = [ (run (healthy // { unit = "failed"; })) ];
      expected = "";
    }
    {
      name = "a damaged count is taken as none";
      damaged = true;
      runs = [ hung ];
      expected = "restart game-server-1";
    }
  ];
in
pkgs.runCommand "stack-start-check" { nativeBuildInputs = stubs; } (
  lib.concatMapStrings (c: ''
    export WORK=$(mktemp -d) RUNTIME_DIRECTORY=$(mktemp -d)
    touch "$WORK/actions"
    ${lib.optionalString (c.damaged or false) ''echo junk > "$RUNTIME_DIRECTORY/restarts"''}
    ${lib.concatMapStrings (r: ''
      printf '%s' ${lib.escapeShellArg r.state} > "$WORK/state"
      [ ! -s "$WORK/state" ] || echo ' 2027-01-02T15:49:08.889755266Z' >> "$WORK/state"
      echo ${lib.escapeShellArg r.log} > "$WORK/log"
      echo ${r.unit} > "$WORK/unit"
      status=0
      bash -euo pipefail ${../modules/containers/stack-start-check.sh} game-server-1 stack-game.service \
        '[minecraft/Main]: Failed to start the minecraft server' 3 || status=$?
      [ "$status" -eq ${toString r.exit} ] || { echo ${lib.escapeShellArg c.name}": exit $status, not ${toString r.exit}" >&2; exit 1; }
    '') c.runs}
    actions=$(tr '\n' ' ' < "$WORK/actions" | sed 's/ $//')
    echo ${lib.escapeShellArg c.name}": $actions"
    [ "$actions" = ${lib.escapeShellArg c.expected} ] || { echo ${lib.escapeShellArg c.name}": expected "${lib.escapeShellArg c.expected} >&2; exit 1; }
  '') cases
  + "touch $out\n"
)
