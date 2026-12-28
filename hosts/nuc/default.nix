# The nuc host: an ASRock Industrial NUC BOX-358H.
#
# Everything host-specific lives here: identity, hardware, and the state
# version. Shared policy lives in ../../modules/base; Docker, which only a
# host that runs containers needs, in ../../modules/containers.
{ inputs, pkgs, ... }:
{
  imports = [
    inputs.disko.nixosModules.disko
    ./disko.nix
    ./hardware-configuration.nix
    ./network.nix
    ./secrets.nix
    ./tailscale.nix
    ./dns.nix
    ./notify.nix
    ./observability.nix
    ./tenants.nix
    ../../modules/base
    ../../modules/containers/docker.nix
    ../../modules/containers/compose-stack.nix
    ../../modules/observability
    ../../modules/dns
    ../../stacks/hello
    ../../stacks/minecraft
  ];

  networking.hostName = "nuc";

  # The LAN's DNS server (modules/dns), on the router's reservation for the
  # nuc (hosts/nuc/network.nix): the address the router's DHCP hands out as
  # the DNS server once Alex switches it over.
  homeserver.dns.listenAddresses = [ "192.168.1.131" ];
  # And the tailnet's, for the devices its access policy allows port 53
  # (modules/dns/tailnet.nix, #225).
  homeserver.dns.tailnet.enable = true;

  nixpkgs.hostPlatform = "x86_64-linux";

  # Panther Lake's Xe3 iGPU and NICs need a current kernel (ADR 0001), and
  # the live USB in hosts/installer boots the same series.
  boot.kernelPackages = pkgs.linuxPackages_latest;
  hardware.cpu.intel.updateMicrocode = true;
  # Firmware the kernel loads at boot, notably the Xe3 iGPU's GuC and HuC
  # microcontroller blobs. The NICs are expected to use igc, which needs none;
  # the hardware survey (#8) confirms the driver.
  hardware.enableRedistributableFirmware = true;

  # The root is encrypted (ADR 0009, hosts/nuc/disko.nix). systemd in the initrd
  # (early boot environment) is what unlocks it with a TPM (Trusted Platform
  # Module) key, and its TPM support adds the TPM software (tpm2-tss) and units
  # to the initrd. From 26.11 the systemd initrd is the only one (the scripted
  # initrd was removed, and setting `boot.initrd.systemd.enable` is an error);
  # TPM support is the default, stated because the unlock depends on it. The
  # tpm_crb driver Intel's firmware TPM uses is built into
  # linuxPackages_latest, so no kernel module is involved.
  boot.initrd.systemd.tpm2.enable = true;

  # Records the release at which this machine's persistent state was created.
  # Per host, because a second machine installed later starts at a later
  # release. Never changed, not even when the nixpkgs input moves on.
  system.stateVersion = "26.05";
}
