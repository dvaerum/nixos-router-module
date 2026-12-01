{
  pkgs ? import <nixpkgs> { },
  nixosModule ? ../.,
}:
###########################################################################
# Pure-eval check (no VM): `dhcp.server.lastIP`, the end of the Kea pool.
#
# Counted like `firstIP` (the Nth address from the network address), so the
# host index must carry across octets on subnets wider than /24 and stop
# early on narrower ones. `null` (default) keeps the pool ending at the last
# usable host address. Out-of-range values are refused by assertions.
###########################################################################
let
  inherit (pkgs) lib;

  evaluate =
    {
      address,
      first ? null,
      last ? null,
    }:
    pkgs.nixos {
      imports = [ nixosModule.nixosModules.default ];
      # Just enough for the system to build, so only this module's assertions can fail.
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "none";
        fsType = "tmpfs";
      };
      system.stateVersion = "25.05";
      my.router = {
        enable = true;
        configInterface.eth1 = {
          mac = null;
          dhcp.server = {
            id = 1;
            inherit address;
          }
          // lib.optionalAttrs (first != null) { firstIP = first; }
          // lib.optionalAttrs (last != null) { lastIP = last; };
        };
      };
    };

  # The pool Kea is given. nixpkgs renders the Kea config in a build step;
  # `.source` is realised (import-from-derivation) and the string context
  # dropped only because the value is just compared here.
  poolOf =
    args:
    let
      text = builtins.readFile (evaluate args).config.environment.etc."kea/dhcp4-server.conf".source;
      kea = (builtins.fromJSON (builtins.unsafeDiscardStringContext text)).Dhcp4;
    in
    (builtins.head (builtins.head kea.subnet4).pools).pool;

  # Messages of the assertions that fail; checked without building Kea.
  failedAssertions =
    args: map (a: a.message) (lib.filter (a: !a.assertion) (evaluate args).config.assertions);

  # Whether building the whole system is refused (what a user sees).
  systemRefused =
    args: !(builtins.tryEval (evaluate args).config.system.build.toplevel.drvPath).success;

  checks = [
    {
      name = "/24 with firstIP 100 and lastIP 250 gives .100 - .250";
      ok =
        poolOf {
          address = "10.10.223.1/24";
          first = 100;
          last = 250;
        } == "10.10.223.100 - 10.10.223.250";
    }
    {
      name = "narrower than /24: 10.0.0.0/26 with lastIP 50 ends at .50";
      ok =
        poolOf {
          address = "10.0.0.1/26";
          last = 50;
        } == "10.0.0.5 - 10.0.0.50";
    }
    {
      name = "wider than /24: 10.10.0.0/22 with lastIP 600 crosses the octet to 10.10.2.88";
      ok =
        poolOf {
          address = "10.10.0.1/22";
          first = 300;
          last = 600;
        } == "10.10.1.44 - 10.10.2.88";
    }
    {
      name = "default (null) keeps the pool end at the last usable host: /24, /26, /22";
      ok =
        poolOf { address = "192.168.1.1/24"; } == "192.168.1.5 - 192.168.1.254"
        && poolOf { address = "10.0.0.1/26"; } == "10.0.0.5 - 10.0.0.62"
        && poolOf { address = "10.10.0.1/22"; } == "10.10.0.5 - 10.10.3.254";
    }
    {
      name = "lastIP equal to the last usable host is accepted on /24, /26 and /22";
      ok =
        failedAssertions {
          address = "192.168.1.1/24";
          last = 254;
        } == [ ]
        &&
          failedAssertions {
            address = "10.0.0.1/26";
            last = 62;
          } == [ ]
        &&
          failedAssertions {
            address = "10.10.0.1/22";
            last = 1022;
          } == [ ];
    }
    {
      name = "lastIP equal to firstIP is accepted";
      ok =
        failedAssertions {
          address = "192.168.1.1/24";
          first = 20;
          last = 20;
        } == [ ];
    }
    {
      name = "lastIP at the broadcast address is refused on /24, /26 and /22";
      ok =
        builtins.length (failedAssertions {
          address = "192.168.1.1/24";
          last = 255;
        }) == 1
        &&
          builtins.length (failedAssertions {
            address = "10.0.0.1/26";
            last = 63;
          }) == 1
        &&
          builtins.length (failedAssertions {
            address = "10.10.0.1/22";
            last = 1023;
          }) == 1;
    }
    {
      name = "the beyond-the-subnet message names the option and the limit";
      ok =
        failedAssertions {
          address = "10.0.0.1/26";
          last = 80;
        } == [
          "my.router.*.eth1.dhcp.server: `lastIP = 80` is beyond the last usable address of `10.0.0.1/26` (62); the broadcast address cannot be handed out."
        ];
    }
    {
      name = "lastIP before an explicit firstIP is refused with its message";
      ok =
        failedAssertions {
          address = "192.168.1.1/24";
          first = 100;
          last = 99;
        } == [
          "my.router.*.eth1.dhcp.server: `lastIP = 99` is before the first address handed out (`firstIP = 100`); it must be greater than or equal to it."
        ];
    }
    {
      name = "lastIP before the default first address (5) is refused";
      ok =
        builtins.length (failedAssertions {
          address = "192.168.1.1/24";
          last = 4;
        }) == 1;
    }
    {
      name = "an invalid lastIP makes evaluating the system fail";
      ok = systemRefused {
        address = "192.168.1.1/24";
        last = 255;
      };
    }
    {
      name = "a valid lastIP evaluates the system";
      ok =
        !systemRefused {
          address = "192.168.1.1/24";
          last = 250;
        };
    }
  ];

  failures = builtins.filter (c: !c.ok) checks;
in
pkgs.runCommand "dhcp-last-ip-check" { } (
  if failures == [ ] then
    "touch $out"
  else
    throw "dhcp-last-ip check(s) failed: ${builtins.toJSON (map (f: f.name) failures)}"
)
