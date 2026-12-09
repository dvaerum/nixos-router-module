{
  pkgs ? import <nixpkgs> { },
  nixosModule ? ../../.,
}:
###########################################################################
# A Nix-built ISO that changes on a switch must reach the PXE server by itself
###########################################################################
#
# `my.router.pxe-boot.nixIsos` reaches the router as a symlink to a store
# directory, and a new build retargets that symlink. The auto-refresh path
# unit used to watch the symlink itself, which follows it to the old (never
# changing) store directory, so deploying a new ISO fired nothing and the
# router kept serving the old one until something else restarted it.
#
# Two builds carry a same-named ISO with different content; the test switches
# from one to the other the way a deploy does and never asks for a refresh.
###########################################################################
let
  routerIp = "192.168.91.1";
  isoFolder = "/var/lib/pxe-isos";
  mountRoot = "/run/pxe-boot/iso-mountpoint";
  isoName = "nix-switch-test.iso";

  # Mock RHEL ISO in the shape of a `nixIsos` package (`$out/iso/<name>`),
  # whose content names the build it came from.
  mockIso =
    tag:
    pkgs.runCommand isoName { nativeBuildInputs = [ pkgs.xorriso ]; } ''
      mkdir -p $out/iso rhel-root/images/pxeboot
      echo "Red Hat GPG Key" > rhel-root/RPM-GPG-KEY-redhat-release
      echo "Mock RHEL kernel" > rhel-root/images/pxeboot/vmlinuz
      echo "Mock RHEL initrd" > rhel-root/images/pxeboot/initrd.img
      echo "stage2-${tag}" > rhel-root/images/install.img
      xorriso -as mkisofs -o $out/iso/${isoName} -V "RHEL-${tag}" -r -J rhel-root/
    '';
in
{
  vm = pkgs.testers.nixosTest {
    name = "router-pxe-boot-nix-iso-switch";
    skipLint = false;

    nodes.router =
      { lib, ... }:
      {
        imports = [ nixosModule.nixosModules.default ];

        virtualisation.vlans = [ 1 ];
        networking.useDHCP = false;

        systemd.tmpfiles.rules = [ "d ${isoFolder} 0755 root root - -" ];

        my.router = {
          enable = true;

          pxe-boot = {
            enable = true;
            isoFolderPath = isoFolder;
            nixIsos = [ (mockIso "v1") ];
          };

          configInterface.eth1 = {
            mac = null;
            dhcp.server = {
              id = 400;
              address = "${routerIp}/24";
              firstIP = 10;
              pxe-boot.enable = true;
            };
            forwarding = true;
          };
        };

        specialisation.v2.configuration.my.router.pxe-boot.nixIsos = lib.mkForce [ (mockIso "v2") ];
      };

    testScript = ''
      menu_path = "/srv/pxeboot/400/grub/grub.cfg"
      iso_mount = "${mountRoot}/${isoName}"


      def served_tag():
          return router.succeed(f"head -n 1 {iso_mount}/images/install.img").strip()


      def prepare_invocation():
          return router.succeed("systemctl show -p InvocationID --value pxe-boot-prepare.service").strip()


      def refresh_runs():
          log = router.succeed("journalctl -u pxe-boot-prepare-refresh.service -o cat --no-pager")
          return log.count("Starting PXE boot preparation")


      router.start()
      router.wait_for_unit("multi-user.target")
      router.wait_for_unit("pxe-boot-prepare.service")

      with subtest("The ISO of the booted build is mounted and listed"):
          router.wait_until_succeeds(f"mountpoint -q {iso_mount}", timeout=120)
          assert served_tag() == "stage2-v1", served_tag()
          router.wait_until_succeeds(f"grep -q '${isoName}' {menu_path}", timeout=60)

      prepare_before = prepare_invocation()
      refreshes_before = refresh_runs()

      with subtest("Switching to a build with a new ISO of the same name serves the new one"):
          router.succeed("/run/current-system/specialisation/v2/bin/switch-to-configuration test")

          # Nobody starts the refresh here: the path unit has to notice.
          router.wait_until_succeeds(
              f"head -n 1 {iso_mount}/images/install.img | grep -q stage2-v2", timeout=120
          )
          assert refresh_runs() > refreshes_before, "the ISO changed without a refresh running"
          router.wait_until_succeeds(f"grep -q '${isoName}' {menu_path}", timeout=60)

      with subtest("It got there by an incremental refresh, not a restart"):
          # A restart would also have remounted everything, but it unexports
          # every ISO and cuts off a client reading one (see nfs-refresh.nix).
          assert prepare_invocation() == prepare_before, "pxe-boot-prepare was restarted"
    '';
  };
}
