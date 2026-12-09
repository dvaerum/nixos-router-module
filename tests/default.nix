{
  pkgs ? import <nixpkgs> { },
  nixosModule ? ../.,
}:
let
  dns-server = import ./dns-server.nix { inherit pkgs nixosModule; };
  pxe-boot = import ./pxe-boot { inherit pkgs nixosModule; };
in
{
  basic-routing = import ./basic-routing.nix { inherit pkgs nixosModule; };
  dhcp-server = import ./dhcp-server.nix { inherit pkgs nixosModule; };
  dhcp-last-ip = import ./dhcp-last-ip.nix { inherit pkgs nixosModule; };
  dhcp-authoritative = import ./dhcp-authoritative.nix { inherit pkgs nixosModule; };
  dhcp-kea-logging = (import ./dhcp-kea-logging.nix { inherit pkgs nixosModule; }).config;
  dhcp-kea-logging-wire = (import ./dhcp-kea-logging.nix { inherit pkgs nixosModule; }).vm;
  dhcp-ntp-servers = import ./dhcp-ntp-servers.nix { inherit pkgs nixosModule; };
  dhcp-ntp-servers-wire = (import ./dhcp-ntp-servers-wire.nix { inherit pkgs nixosModule; }).vm;
  dhcp-ntp-servers-global-wire =
    (import ./dhcp-ntp-servers-wire.nix { inherit pkgs nixosModule; }).globalVm;
  dhcp-ntp-server-enable-wire =
    (import ./dhcp-ntp-servers-wire.nix { inherit pkgs nixosModule; }).serveVm;
  dhcp-authoritative-wire = (import ./dhcp-authoritative-wire.nix { inherit pkgs nixosModule; }).vm;
  dhcp-client-use-routes = import ./dhcp-client-use-routes.nix { inherit pkgs nixosModule; };
  bridge-multicast-snooping = import ./bridge-multicast-snooping.nix { inherit pkgs nixosModule; };
  vxlan = import ./vxlan.nix { inherit pkgs nixosModule; };
  dns-server = dns-server.vm;
  dns-server-disabled = dns-server.disabledCheck;
  pxe-boot = pxe-boot.vm;
  pxe-boot-tftp-warnings = pxe-boot.tftpWarningsCheck;
  pxe-boot-kea-client-classes = pxe-boot.keaPxeClientClassesCheck;
  pxe-boot-nix-isos-wiring = pxe-boot.nixIsosWiringCheck;
  pxe-boot-iso-download-rate-limit = pxe-boot.isoDownloadRateLimitCheck;
  pxe-boot-full-disable = pxe-boot.fullDisableCheck;
  pxe-boot-nfs-wiring = pxe-boot.nfsWiringCheck;
  pxe-boot-secure-boot = (import ./pxe-boot/secure-boot.nix { inherit pkgs nixosModule; }).vm;
  pxe-boot-nixos-nfs = (import ./pxe-boot/nixos-nfs.nix { inherit pkgs nixosModule; }).vm;
  pxe-boot-nfs-refresh = (import ./pxe-boot/nfs-refresh.nix { inherit pkgs nixosModule; }).vm;
  pxe-boot-nix-iso-switch = (import ./pxe-boot/nix-iso-switch.nix { inherit pkgs nixosModule; }).vm;
  pxe-boot-picky-client = (import ./pxe-boot/picky-client.nix { inherit pkgs nixosModule; }).vm;
  iso-builder-network-download-options = import ./iso-builder-network-download-options.nix {
    inherit pkgs;
  };
  iso-builder-kernel-selection = import ./iso-builder-kernel-selection.nix { inherit pkgs; };
  iso-builder-nfs-boot = import ./iso-builder-nfs-boot.nix { inherit pkgs; };
}
