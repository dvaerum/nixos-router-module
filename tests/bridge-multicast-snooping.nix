{
  pkgs ? import <nixpkgs> { },
  nixosModule ? ../.,
}:
###########################################################################
# Pure-eval check (no VM): `bridgeInterfaces.<name>.multicastSnooping`
# decides whether the bridge's systemd-networkd .netdev file turns IGMP
# snooping on. The default keeps the file as it was before the option
# existed, and a bridge without `multicast` gets an empty bridgeConfig.
###########################################################################
let
  inherit (pkgs) lib;

  render =
    bridges:
    let
      evaluated = pkgs.nixos {
        imports = [ nixosModule.nixosModules.default ];
        my.router = {
          enable = true;
          configInterface.eth1 = {
            mac = null;
            bridges = map (name: { inherit name; }) (builtins.attrNames bridges);
          };
          bridgeInterfaces = bridges;
        };
      };
    in
    name: evaluated.config.systemd.network.netdevs."30-${name}".bridgeConfig;

  default = render { br-default.multicast = true; };
  off = render {
    br-off = {
      multicast = true;
      multicastSnooping = false;
    };
  };
  explicitOn = render {
    br-on = {
      multicast = true;
      multicastSnooping = true;
    };
  };
  plain = render { br-plain = { }; };
  plainSnoopingOff = render { br-plain.multicastSnooping = false; };

  checks = [
    {
      name = "default: snooping stays on, the querier is on (the file as before the option)";
      ok =
        default "br-default" == {
          MulticastSnooping = true;
          MulticastQuerier = true;
        };
    }
    {
      name = "explicit true is the same as the default";
      ok = explicitOn "br-on" == default "br-default";
    }
    {
      name = "multicastSnooping = false: snooping off, the querier stays on";
      ok =
        off "br-off" == {
          MulticastSnooping = false;
          MulticastQuerier = true;
        };
    }
    {
      name = "a bridge without multicast has an empty bridgeConfig, even with the option set";
      ok = plain "br-plain" == { } && plainSnoopingOff "br-plain" == { };
    }
  ];

  failures = builtins.filter (c: !c.ok) checks;
in
pkgs.runCommand "bridge-multicast-snooping-check" { } (
  if failures == [ ] then
    "touch $out"
  else
    throw "bridge-multicast-snooping check(s) failed: ${builtins.toJSON (map (f: f.name) failures)}"
)
