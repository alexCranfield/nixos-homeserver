{
  description = "Declarative NixOS home server on an ASRock NUC BOX-358H";

  inputs = {
    # Pinned by explicit URL, never the bare name `nixpkgs`. ADR 0007: the
    # workstation's Determinate Nix rewrites the bare name to a FlakeHub
    # snapshot, which would make the workstation and the server disagree.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # Declared now so the lock file is complete and later tickets only wire
    # them up. `follows` keeps a single nixpkgs in the lock rather than one
    # per input.
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
      # `follows` only redirects the input named, not that input's own inputs.
      # comin's formatter tooling otherwise pulls nixpkgs-unstable into the lock
      # as a second full nixpkgs, which the weekly lock bump would then churn on.
      inputs.treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    };

    # The tenant microVMs (virtual machines), ADR 0013. No release tags
    # upstream: the lock pins a commit, and the weekly bump moves it with
    # nixpkgs, which it follows.
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
      # Its other input, the Spectrum OS repository, is fetched from
      # spectrum-os.org and used only for a cloud-hypervisor graphics package
      # this flake never builds. Pointed at this flake instead, so nothing
      # here depends on that server being up.
      inputs.spectrum.follows = "";
    };
  };

  # `outputs` is a function. It receives the resolved inputs and returns the
  # attribute set that becomes this flake's outputs.
  outputs =
    { self, nixpkgs, ... }@inputs:
    let
      # Both the workstation (WSL) and the server are x86_64-linux, so there is
      # no need for a multi-system helper here.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      nixosConfigurations.nuc = nixpkgs.lib.nixosSystem {
        # Makes `inputs` available to every module, for the disko, sops-nix and
        # comin modules.
        specialArgs = { inherit inputs; };
        modules = [ ./hosts/nuc ];
      };

      # The nuc configuration plus a throwaway key, so a local VM can actually
      # decrypt the test secret. Build and run it with `just vm-secrets` once
      # ticket 0.7 lands; until then see docs/runbooks/secrets.md.
      nixosConfigurations.nuc-vmtest = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs; };
        modules = [
          ./hosts/nuc
          ./modules/dev/vm-secrets.nix
        ];
      };

      # Live USB for the hardware survey and the install, with the latest
      # kernel and the ops key. Build with `just iso`; see hosts/installer.
      nixosConfigurations.installer = nixpkgs.lib.nixosSystem {
        modules = [ ./hosts/installer ];
      };

      # Toolchain for working on this repo. direnv loads it on `cd` via .envrc,
      # so `just` and `sops` are on PATH without `nix shell` each time. Pinned
      # by flake.lock like everything else, per ADR 0007.
      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          # The Nix the server runs: NixOS defaults `nix.package` to this same
          # package. Everything run in this shell, including `just check` in CI,
          # evaluates the flake with the Nix comin will use (ADR 0007). Taken
          # from pkgs rather than from the nuc configuration, so a broken host
          # config cannot stop the shell, and its tools, from starting. The
          # `devshell-nix-matches-server` check catches the two drifting apart.
          nix
          just # task runner; see ./justfile
          sops # edit and decrypt secrets/
          age # generate and inspect age keys
          ssh-to-age # host SSH key -> age recipient, needed by ticket 1.7 (#14)
          nixfmt-tree # the formatter, also reachable as `nix fmt`
          editorconfig-checker # enforces .editorconfig in `just check`
          actionlint # lints .github/workflows in `just check`
          jq # reads .github/ci-shards.json in `just check` and `just check-shard`
          shellcheck # actionlint runs it on each workflow's `run:` scripts
          nixos-anywhere # bare-metal install, ticket 1.6 (#13)
          nixos-rebuild # manual deploy escape hatch, `just deploy`
        ];
      };

      # `nix fmt`. RFC 166 style, so the code matches what is read everywhere
      # else. nixfmt-tree rather than bare nixfmt: `nix fmt` invokes the
      # formatter with no arguments, which bare nixfmt reads as empty stdin and
      # rejects. The wrapper walks the tree instead.
      formatter.${system} = pkgs.nixfmt-tree;

      # `nix flake check` evaluates these, and builds any not already built or
      # cached, so a broken configuration fails in CI before it reaches the
      # server.
      checks.${system} = {
        toplevel = self.nixosConfigurations.nuc.config.system.build.toplevel;

        # Ticket 1.3 (#10): key-only SSH as ops, root refused, the pinned release
        # (26.11 since #221) booted.
        base-ssh = import ./tests/base-ssh.nix { inherit pkgs inputs nixpkgs; };

        # Ticket 1.2 (#9): the partitioning script nixos-anywhere will run.
        disko-script = self.nixosConfigurations.nuc.config.system.build.diskoScript;

        # Tickets 1.2 (#9) and 1.0 (#57): the encrypted layout boots, asks for
        # the passphrase, then unlocks from the TPM, as ADR 0009 says.
        disk-tpm = import ./tests/disk-tpm.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 1.4 (#11): reserved address on the right port, the name, and a
        # LAN scan that finds nothing open (SSH closed there in 1.7, #14).
        network = import ./tests/network.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket #164: the LAN's DNS through Blocky and Unbound, blocking by
        # group, local names, and nothing but port 53 open to the LAN.
        dns = import ./tests/dns.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 1.5 (#12): ops logs in over the tailnet from another network,
        # and the tailnet sees only SSH.
        tailscale = import ./tests/tailscale.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 4.0 (#135): friends reach a game port over the tailnet and
        # nothing else; the LAN does not reach it (ADR 0011).
        game-access = import ./tests/game-access.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 2.1 (#16): comin runs, follows `main`, and ignores a
        # `testing-nuc` branch, which would bypass review.
        comin = import ./tests/comin.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 2.3 (#18): a kernel change reboots in the window, a
        # configuration-only change does not.
        reboot-window = import ./tests/reboot-window.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 2.5 (#20): failures reach the webhook, cut to Discord's limit
        # with mentions off, and a successful deploy stays quiet.
        notify = import ./tests/notify.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket #161: public status messages reach the public webhook and the
        # game's chat, pinging no one, and the reboot window warns first.
        announce = import ./tests/announce.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 3.1 (#22): ports Docker publishes without an address bind
        # to loopback, on every network, and nobody has the docker group.
        docker = import ./tests/docker.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 3.2 (#23): a stack becomes a systemd unit, keeps its
        # containers in its slice, survives a Docker restart and restarts
        # alone when its files change.
        compose-stack = import ./tests/compose-stack.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 3.3 (#24): a stack's data directory is a btrfs subvolume
        # owned by the stack's fixed user, and a plain directory in its place
        # fails the data unit.
        stack-data = import ./tests/stack-data.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 6.7 (#197): stand-ins for the tenant VMs reach the internet
        # and Blocky, nothing else, and the VM state directory is a NOCOW
        # btrfs subvolume (ADR 0013).
        tenant-net = import ./tests/tenant-net.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 6.9 (#199): the runner's guest module on a plain node
        # deploys a local repo, posts a broken commit to a stub webhook, and
        # keeps platform faults to Alex's metric.
        tenant-runner = import ./tests/tenant-runner.nix {
          inherit pkgs;
          inherit (nixpkgs) lib;
        };

        # Ticket 6.10 (#200): the dev VM's module on a plain node: the
        # tenant logs in with their key alone, has Claude Code, sudo and
        # Docker, and the VM's keys are made once and kept.
        tenant-dev = import ./tests/tenant-dev.nix {
          inherit pkgs;
          inherit (nixpkgs) lib;
        };

        # Ticket 6.8 (#198): the probes `just tenant-smoke` runs inside the
        # tenant VMs, which no Nix package wraps, pass shellcheck.
        tenant-smoke = pkgs.runCommand "tenant-smoke" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
          shellcheck -s bash ${./modules/tenants/smoke.sh}
          touch $out
        '';

        # Ticket 6.7 (#197): a tenant VM name that the firewall rules would
        # not match (or that Docker's `br-*` rule would), one too long for a
        # tap, or a second VM on the same address fails evaluation; a good
        # one passes, so the check can tell them apart.
        # The host's assertions only, not a build of it, which would evaluate
        # every tenant VM's whole system four more times.
        tenant-names =
          let
            evaluates =
              vms:
              let
                inherit
                  (nixpkgs.lib.nixosSystem {
                    specialArgs = { inherit inputs; };
                    modules = [
                      ./hosts/nuc
                      { homeserver.tenants.vms = vms; }
                    ];
                  })
                  config
                  ;
              in
              builtins.all (a: a.assertion) config.assertions;
          in
          assert evaluates { tenant-ok.index = 9; };
          assert !evaluates { br-tenant.index = 9; };
          assert !evaluates { tenant-much-too-long.index = 9; };
          assert !evaluates { tenant-twin.index = 2; };
          assert
            !evaluates {
              tenant-both = {
                index = 9;
                dev = true;
                runner = true;
              };
            };
          # Claude Code is the one unfree package allowed (#200).
          assert (builtins.tryEval self.nixosConfigurations.nuc.pkgs.claude-code.drvPath).success;
          assert !(builtins.tryEval self.nixosConfigurations.nuc.pkgs.unrar.drvPath).success;
          # The real host runs every configured tenant VM. The tenants module
          # switches itself off in a test VM, so a wrong test-VM detection
          # empties this list without any error: on 26.11 it did (#221).
          # Removing every tenant, or declaring a microVM outside
          # homeserver.tenants, would need this changed too.
          assert
            let
              nuc = self.nixosConfigurations.nuc.config;
              vms = builtins.attrNames nuc.homeserver.tenants.vms;
            in
            vms != [ ] && builtins.attrNames nuc.microvm.vms == vms;
          pkgs.runCommand "tenant-names" { } "touch $out";

        # Ticket 3.4 (#25): Prometheus scrapes the host, its containers and
        # comin, and nothing that collects metrics is reachable from the LAN.
        observability = import ./tests/observability.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
        };

        # Ticket 3.2 (#23): compose files under stacks/ publish only declared
        # ports, and mount neither the Docker socket nor anything outside
        # their stack's data directory (ADR 0006).
        compose-check = import ./tests/compose-check.nix {
          inherit pkgs;
          manifest = self.nixosConfigurations.nuc.config.homeserver.stacksManifest;
          stacks = ./stacks;
        };

        # Ticket 3.2 (#23): the crash watcher posts at least once per window
        # and pings at most once, at the crash cadences it lists.
        stack-watch = import ./tests/stack-watch.nix { inherit pkgs; };

        # #239: a start that failed without exiting is restarted, at most
        # three times; slow and healthy containers are left alone.
        stack-start-check = import ./tests/stack-start-check.nix { inherit pkgs; };

        # Ticket #27: every alert rule is valid, fires once its
        # condition has held for its duration, and stays quiet short of it.
        alert-rules = import ./tests/alert-rules.nix { inherit pkgs; };

        # Ticket #224: the end of life of a NixOS release, as the alert
        # NixosReleaseEnding counts it: the start of the day after it ends.
        release-end =
          let
            end = import ./modules/observability/release-end.nix;
          in
          assert end "26.05" == 1798761600; # 2027-01-01, the day after 2026-12-31
          assert end "26.11" == 1814400000; # 2027-07-01, the day after 2027-06-30
          assert end "25.11" == 1782864000; # 2026-07-01
          assert end "29.05" == 1893456000; # 2030-01-01
          pkgs.runCommand "release-end" { } "touch $out";

        # Ticket #224: the weekly update merges itself only when nixpkgs
        # alone moved; unit tests of that decision in scripts/flake_update.py.
        flake-update = pkgs.runCommand "flake-update" { } ''
          ${pkgs.python3}/bin/python3 -I ${./tests/flake-update.py} ${./scripts}
          touch $out
        '';

        # Ticket #27: the relay from Alertmanager to Discord, unit-tested.
        alert-relay = import ./tests/alert-relay.nix { inherit pkgs; };

        # Ticket #27: alert conditions on the host reach the webhook through
        # Prometheus, Alertmanager and the relay, once, and resolve. Two
        # checks, each half of the subtests on the same machine, so that CI
        # runs them side by side (#182).
        alerting-a = import ./tests/alerting.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
          half = "a";
        };
        alerting-b = import ./tests/alerting.nix {
          inherit pkgs inputs;
          inherit (nixpkgs) lib;
          half = "b";
        };

        # Fails `nix flake check` if the server stops using the dev shell's Nix,
        # for example after a `nix.package` override on the host.
        devshell-nix-matches-server =
          let
            server = self.nixosConfigurations.nuc.config.nix.package;
          in
          if server.outPath == pkgs.nix.outPath then
            pkgs.emptyFile
          else
            throw "the dev shell has ${pkgs.nix.name} but nuc runs ${server.name}; use pkgs.nix on the host (ADR 0007: no nix.package override) or update devShells.default to match";
      };
    };
}
