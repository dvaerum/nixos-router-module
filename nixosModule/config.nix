{
  pkgs,
  config,
  lib,
  netLib,
  ...
}:
let
  functions-general = import ./functions/general.nix {
    inherit
      pkgs
      lib
      config
      netLib
      ;
  };
  inherit (functions-general)
    # To-do: Re-visit the use of this function,
    #        now that I know more there may be a better way of doing this
    recursiveMerge
    cfg
    cfgConfigInterface
    cfgDefaultRouteInterface
    cfgSetDhcpServerInterfaceOnly
    cfgSetDhcpServerInterfaceOnlyFilter
    qualifyingSuffixFor
    vlanName
    vlanFilename
    bridgeFilename
    vxlanFilename
    vxlansOnDevice
    interfaceFilename
    allInterfaces
    systemdNetworkDHCP
    ;

  ipv4_fn = import ./functions/ipv4.nix { inherit lib netLib; };

  runScriptEntries = cfg.dhcp.server.hooksLibraries.run_script;

  # See `setHooksLibraries.run_script`'s description for why every entry
  # here is dispatched from one generated script behind a single
  # hooks-libraries entry.
  #
  # `pkgs.writeShellScript`, not the usual `writeShellApplication`: Kea's
  # `KEA_HOOK_SCRIPTS_PATH` check (nixpkgs' services.kea module sets it to
  # "/nix/store") requires the script's PARENT DIRECTORY to be exactly
  # `/nix/store` -- a `writeShellApplication` output lives at
  # "<drv>/bin/<name>" and fails that check ("invalid path specified").
  # `writeShellScript` instead IS the file directly at the top level of its
  # own store path, satisfying the exact-match requirement. Trade-off: no
  # automatic shellcheck/PATH-closure injection for this one script.
  runScriptDispatcher = pkgs.writeShellScript "kea-run-script-dispatcher" (
    ''
      set -euo pipefail
      hook_point="''${1:-}"
      status=0
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (_name: entry: ''
        case "$hook_point" in
        ${lib.concatStringsSep "|" entry.triggers})
          ${
            lib.concatStringsSep " " (
              lib.mapAttrsToList (k: v: "${k}=${lib.escapeShellArg v}") entry.environment
            )
          } ${lib.escapeShellArg entry.path} "$@" || status=$?
          ;;
        esac
      '') runScriptEntries
    )
    + ''
      exit "$status"
    ''
  );

  # Index (counted from the network address) of the first address a DHCP
  # server hands out; the option's own default is 5.
  dhcpFirstIndex = dhcp_server: if dhcp_server.firstIP == null then 5 else dhcp_server.firstIP;

  # Whether the module's NTP server (ntpd) serves this DHCP subnet: its own
  # `ntpServerEnable` if set, else the global one.
  ntpServerEnabledFor =
    dhcp_interface_conf:
    if dhcp_interface_conf.dhcp.server.ntpServerEnable != null then
      dhcp_interface_conf.dhcp.server.ntpServerEnable
    else
      cfg.dhcp.server.generalSettings.ntpServerEnable;
in
(lib.mkIf cfg.enable {
  assertions =
    lib.lists.concatMap (vxlan_conf: [
      {
        assertion =
          lib.length (
            lib.filter (x: x) [
              (vxlan_conf.remote != null)
              (vxlan_conf.group != null)
              vxlan_conf.listen
            ]
          ) == 1;
        message = "my.router.vxlanInterfaces.${vxlan_conf.name}: set exactly one of `remote` (unicast), `group` (multicast) or `listen` (hub).";
      }
      {
        assertion = (vxlan_conf.group == null) == (vxlan_conf.device == null);
        message = "my.router.vxlanInterfaces.${vxlan_conf.name}: `group` and `device` must be set together (multicast mode needs the underlay `device`).";
      }
      {
        assertion =
          vxlan_conf.device == null
          || lib.any (i: i.name == vxlan_conf.device) (
            lib.attrsets.attrValues cfgConfigInterface ++ lib.attrsets.attrValues cfg.bridgeInterfaces
          );
        message = "my.router.vxlanInterfaces.${vxlan_conf.name}: `device = \"${toString vxlan_conf.device}\"` is not a `configInterface` or `bridgeInterfaces` entry.";
      }
    ]) (lib.attrsets.attrValues cfg.vxlanInterfaces)
    ++ lib.lists.concatMap (
      dhcp_interface_conf:
      let
        dhcp_server = dhcp_interface_conf.dhcp.server;
        where = "my.router.*.${dhcp_interface_conf.interfaceName}.dhcp.server";
        # Index of the last usable host address, the highest `lastIP` allowed.
        maxIndex = (ipv4_fn.fromCidrString dhcp_server.address).addresses;
      in
      lib.optionals (dhcp_server.lastIP != null) [
        {
          assertion = dhcp_server.lastIP >= dhcpFirstIndex dhcp_server;
          message = "${where}: `lastIP = ${toString dhcp_server.lastIP}` is before the first address handed out (`firstIP = ${toString (dhcpFirstIndex dhcp_server)}`); it must be greater than or equal to it.";
        }
        {
          assertion = dhcp_server.lastIP <= maxIndex;
          message = "${where}: `lastIP = ${toString dhcp_server.lastIP}` is beyond the last usable address of `${dhcp_server.address}` (${toString maxIndex}); the broadcast address cannot be handed out.";
        }
      ]
    ) cfgSetDhcpServerInterfaceOnly;

  warnings =
    lib.forEach
      (lib.lists.filter (
        ic:
        lib.hasAttr "dhcp" ic
        && ic.dhcp != null
        && (lib.lists.last (lib.attrsets.attrNames ic.dhcp)) == "client"
        && ic.dhcp.client.useRoutes == false
        && ic.name == cfgDefaultRouteInterface
      ) allInterfaces)
      (ic: ''
        my.router: interface "${ic.name}" is `defaultRouteInterface` but has
        `dhcp.client.useRoutes = false;` -- it will still take the DHCP-advertised
        gateway (option 3) but will NOT accept any classless static routes
        (option 121) the same DHCP server advertises alongside it.
      '');

  systemd.network =
    # lib.debug.traceValSeq
    (
      recursiveMerge (
        (lib.lists.forEach (builtins.attrValues cfgConfigInterface) (interface_conf: {
          links = lib.attrsets.optionalAttrs (!builtins.isNull interface_conf.mac) {
            "${interfaceFilename interface_conf.name}" = {
              matchConfig.PermanentMACAddress = interface_conf.mac;
              linkConfig = interface_conf.linkConfig // {
                Name = interface_conf.name;
              };
            };
          };

          networks = {
            "${interfaceFilename interface_conf.name}" = {
              enable = true;
              matchConfig.Name = interface_conf.name;
              vlan = lib.lists.forEach interface_conf.vlans (vlan_conf: vlanName vlan_conf);
              bridge = lib.lists.forEach interface_conf.bridges (bridge_conf: bridge_conf.name);
              vxlan = vxlansOnDevice interface_conf.name;
            }
            // systemdNetworkDHCP {
              interfaceName = interface_conf.name;
              interfaceConf = interface_conf;
            };
          }
          // builtins.listToAttrs (
            lib.lists.forEach interface_conf.vlans (vlan_conf: {
              name = vlanFilename vlan_conf;
              value = {
                enable = true;
                matchConfig.Name = vlanName vlan_conf;
                bridge = lib.lists.forEach vlan_conf.bridges (bridge_conf: bridge_conf.name);
              }
              // systemdNetworkDHCP {
                interfaceName = vlanName vlan_conf;
                interfaceConf = vlan_conf;
              };
            })
          );

          netdevs = (
            builtins.listToAttrs (
              lib.concatLists (
                lib.lists.forEach interface_conf.vlans (vlan_conf: [
                  {
                    name = vlanFilename vlan_conf;
                    value = {
                      enable = true;
                      netdevConfig = {
                        Kind = "vlan";
                        Name = vlanName vlan_conf;
                      };

                      vlanConfig = {
                        Id = vlan_conf.id;
                      };
                    };
                  }
                ])
              )
            )
          );

          wait-online.ignoredInterfaces = lib.optionals (interface_conf.dhcp == null) [ interface_conf.name ];
        }))
        ++ (lib.lists.forEach (lib.attrsets.attrValues cfg.bridgeInterfaces) (bridge_conf: {
          netdevs = {
            "${bridgeFilename bridge_conf}" = {
              enable = true;
              netdevConfig = {
                Kind = "bridge";
                Name = bridge_conf.name;
              };
              # When multicast routing (pimd) is enabled on the bridge, make the
              # bridge itself act as an IGMP querier. IGMP snooping is on by default,
              # but without a querier on the segment the bridge's mdb entries time out
              # and it silently stops forwarding multicast to its ports.
              # `multicastSnooping = false` floods multicast to every port instead.
              bridgeConfig = lib.attrsets.optionalAttrs bridge_conf.multicast {
                MulticastSnooping = bridge_conf.multicastSnooping;
                MulticastQuerier = true;
              };
            };
          };

          networks = {
            "${bridgeFilename bridge_conf}" = {
              enable = true;
              matchConfig.Name = bridge_conf.name;
              vxlan = vxlansOnDevice bridge_conf.name;
            }
            // systemdNetworkDHCP {
              interfaceName = bridge_conf.name;
              interfaceConf = bridge_conf;
            };
          };

          wait-online.ignoredInterfaces = lib.optionals (bridge_conf.dhcp == null) [ bridge_conf.name ];
        }))
        ++ (lib.lists.forEach (lib.attrsets.attrValues cfg.vxlanInterfaces) (vxlan_conf: {
          netdevs = {
            "${vxlanFilename vxlan_conf}" = {
              enable = true;
              netdevConfig = {
                Kind = "vxlan";
                Name = vxlan_conf.name;
              };
              vxlanConfig = {
                # Unicast has no underlying link bound via `VXLAN=`, so
                # without this the device waits forever for one. Multicast
                # mode is bound to `device` (see `vxlansOnDevice`).
                Independent = vxlan_conf.group == null;
                VNI = vxlan_conf.vni;
                DestinationPort = vxlan_conf.destinationPort;
              }
              // lib.attrsets.optionalAttrs (vxlan_conf.remote != null) {
                Remote = vxlan_conf.remote;
              }
              // lib.attrsets.optionalAttrs (vxlan_conf.group != null) {
                Group = vxlan_conf.group;
              }
              // lib.attrsets.optionalAttrs vxlan_conf.listen {
                # No fixed peer: learn each client's address from its frames.
                MacLearning = true;
              }
              // lib.attrsets.optionalAttrs (vxlan_conf.local != null) {
                Local = vxlan_conf.local;
              };
            };
          };

          networks = {
            "${vxlanFilename vxlan_conf}" = {
              enable = true;
              matchConfig.Name = vxlan_conf.name;
              bridge = lib.lists.forEach vxlan_conf.bridges (bridge_conf: bridge_conf.name);
            }
            // systemdNetworkDHCP {
              interfaceName = vxlan_conf.name;
              interfaceConf = vxlan_conf;
            };
          };

          wait-online.ignoredInterfaces = lib.optionals (vxlan_conf.dhcp == null) [ vxlan_conf.name ];
        }))
      )
    );

  systemd.services.kea-dhcp4-server = {
    serviceConfig = {
      Restart = lib.mkForce "always";
      RestartSec = "10s";
    };
  };
  services.kea.dhcp4 =
    let
      dhcp_server_interface_pxeboot_enabled = cfgSetDhcpServerInterfaceOnlyFilter (
        dhcp_interface_conf: dhcp_interface_conf.dhcp.server.pxe-boot.enable
      );

      # Additive alongside PXE's own (unmodified) hardcoded classes below --
      # the per-subnet `id` suffix on both guarantees the two can never
      # collide, so no merging/dedup logic is needed between them.
      userClientClasses = lib.lists.concatMap (
        dhcp_interface_conf:
        let
          dhcp_server = dhcp_interface_conf.dhcp.server;
        in
        lib.mapAttrsToList (
          localName: classCfg:
          classCfg
          // {
            name = "${localName}-${builtins.toString dhcp_server.id}";
            only-if-required = true;
          }
        ) dhcp_server.clientClasses
      ) cfgSetDhcpServerInterfaceOnly;
    in
    lib.attrsets.optionalAttrs (lib.length cfgSetDhcpServerInterfaceOnly > 0) {
      enable = true;
      settings = {
        # A list since Kea 3.0; the single-socket key `control-socket` is the same key and a config with both is
        # refused. A host adds more sockets (an `http` one needs a login since Kea 3.2) with its own
        # `services.kea.dhcp4.settings.control-sockets` entries: lists merge.
        control-sockets = [
          {
            socket-type = "unix";
            socket-name = "/run/kea/kea4-ctrl-socket";
          }
        ];

        interfaces-config = {
          interfaces = lib.forEach cfgSetDhcpServerInterfaceOnly (
            dhcp_interface_conf: dhcp_interface_conf.interfaceName
          );

          # Handles network interfaces not being ready (because they are down)
          # Will retry every 5secs for 1 hour and
          # if it still does not work it will fail the service
          service-sockets-max-retries = 720;
          service-sockets-retry-wait-time = 5000; # 5secs
          service-sockets-require-all = true;
        };
        lease-database = {
          name = builtins.toString cfg.dhcp.server.leaseDatabase.name;
          persist = cfg.dhcp.server.leaseDatabase.persist;
          type = cfg.dhcp.server.leaseDatabase.type;
        };

        rebind-timer = cfg.dhcp.server.generalSettings.rebindTimer;
        renew-timer = cfg.dhcp.server.generalSettings.renewTimer;
        valid-lifetime = cfg.dhcp.server.generalSettings.validLifetime;
        authoritative = cfg.dhcp.server.generalSettings.authoritative;

        loggers = [
          (
            {
              name = "kea-dhcp4";
              output-options = [
                {
                  output = "stdout";
                  pattern = "%-5p [%c/T-%t] %m\n";
                }
              ];
              severity = cfg.dhcp.server.generalSettings.logSeverity;
            }
            // lib.attrsets.optionalAttrs (cfg.dhcp.server.generalSettings.logDebugLevel != null) {
              debuglevel = cfg.dhcp.server.generalSettings.logDebugLevel;
            }
          )
        ];

        subnet4 = lib.forEach cfgSetDhcpServerInterfaceOnly (
          dhcp_interface_conf:
          let
            dhcp_server = dhcp_interface_conf.dhcp.server;

            cidr = ipv4_fn.fromCidrString dhcp_server.address;

            subnet = "${cidr.network}/${builtins.toString cidr.prefix}";

            dhcpFirstIP = ipv4_fn.nthAddress subnet (dhcpFirstIndex dhcp_server);

            dhcpLastIP =
              if dhcp_server.lastIP == null then cidr.maxAddr else ipv4_fn.nthAddress subnet dhcp_server.lastIP;

            domainNames = dhcp_server.domainName ++ cfg.dhcp.server.generalSettings.domainName;

            # This subnet's own value, else the global one; null (both unset)
            # means "this router", [] means none.
            chosenNtpServers =
              if dhcp_server.ntp-servers != null then
                dhcp_server.ntp-servers
              else
                cfg.dhcp.server.generalSettings.ntpServers;

            # The default (nothing chosen) is "this router", which only makes
            # sense where ntpd actually serves this subnet: not when it is
            # switched off for it, nor when ntpd is disabled from outside.
            ntpServers =
              if
                chosenNtpServers == null && !(ntpServerEnabledFor dhcp_interface_conf && config.services.ntp.enable)
              then
                [ ]
              else
                chosenNtpServers;
          in
          {
            id = dhcp_server.id;
            pools = [
              (
                {
                  pool = "${dhcpFirstIP} - ${dhcpLastIP}";
                }
                // lib.attrsets.optionalAttrs dhcp_server.reservations-only {
                  client-class = "KNOWN";
                }
              )
            ];

            subnet = subnet;
            interface = dhcp_interface_conf.interfaceName;

            option-data =
              # null -> advertise the router itself; [] -> advertise no DNS;
              # a non-empty list -> advertise exactly those servers.
              lib.lists.optional (dhcp_server.dns-servers != [ ]) {
                # code = 6;
                name = "domain-name-servers";
                csv-format = true;
                data =
                  if dhcp_server.dns-servers == null then
                    cidr.address
                  else
                    lib.strings.concatStringsSep ", " dhcp_server.dns-servers;
              }
              # Same convention for NTP (see `ntpServers` above): null -> the router
              # itself (the module runs an NTP server on every DHCP-served
              # subnet); [] -> none.
              ++ lib.lists.optional (ntpServers != [ ]) {
                # code = 42;
                name = "ntp-servers";
                csv-format = true;
                data = if ntpServers == null then cidr.address else lib.strings.concatStringsSep ", " ntpServers;
              }
              ++ lib.lists.optional (dhcp_server.default-route) {
                # code = 3;
                name = "routers";
                data = if dhcp_server.gateway == null then cidr.address else dhcp_server.gateway;
              }
              ++ lib.lists.optional (dhcp_server.classless-static-route) {
                # source (example): https://github.com/isc-projects/kea/blob/60222843a6b2c4e7a6c7d4e63f88d0dcfa0d5b97/doc/examples/kea4/all-options.json#L1322-L1328
                name = "classless-static-route";
                data =
                  lib.strings.concatImapStringsSep ", "
                    (
                      _pos: dhcp_server_interface_conf:
                      let
                        tmp_cidr = ipv4_fn.fromCidrString dhcp_server_interface_conf.dhcp.server.address;
                        tmp_subnet = "${tmp_cidr.network}/${builtins.toString tmp_cidr.prefix}";
                      in
                      "${tmp_subnet} - ${cidr.address}"
                    )
                    (
                      lib.lists.filter (
                        dhcp_server_interface_conf:
                        dhcp_server_interface_conf.dhcp.server.address != dhcp_interface_conf.dhcp.server.address
                      ) cfgSetDhcpServerInterfaceOnly
                    );
              }
              ++ lib.lists.optional (lib.length domainNames > 0) {
                name = "domain-name";
                csv-format = true;
                data = lib.strings.concatMapStringsSep ", " (domain: lib.toLower domain) domainNames;
              };

            reservations = lib.mapAttrsToList (
              mac: value:
              {
                hw-address =
                  if (ipv4_fn.fnValidMacAddress mac) then
                    mac
                  else
                    throw ''The attribute key "${mac}", for DHCP reservations, is not a valid MAC address'';
              }
              // lib.attrsets.optionalAttrs (value.ip-address != null) {
                ip-address = value.ip-address;
              }
              // lib.attrsets.optionalAttrs (value.hostname != null) {
                hostname = value.hostname;
              }
            ) dhcp_interface_conf.dhcp.server.reservations;
          }
          // lib.attrsets.optionalAttrs (dhcp_server.authoritative != null) {
            # Only written when this subnet overrides the global value: an
            # unset subnet inherits `authoritative` inside Kea itself.
            authoritative = dhcp_server.authoritative;
          }
          // lib.attrsets.optionalAttrs (qualifyingSuffixFor dhcp_interface_conf != null) {
            # Qualifies a reservation's `hostname` (and, per Kea's default
            # `ddns-replace-client-name: never`, a pool client's own DHCP
            # option-12 hostname) into the FQDN reported via LEASE4_HOSTNAME
            # to the DHCP-lease hook -- consumed by
            # dns-server-lease-hook.sh, see nixosModule/config-dns.nix.
            ddns-qualifying-suffix = qualifyingSuffixFor dhcp_interface_conf;
          }
          // lib.attrsets.optionalAttrs dhcp_server.pxe-boot.enable {
            # Match PXE clients by MAC only (ignore the DHCP client-id) on this
            # subnet. UEFI PXE firmware, the OS installer and the installed OS
            # present DIFFERENT DUID-derived client-ids for the SAME MAC across
            # boot phases. With kea's default (match-client-id = true) a still-
            # valid lease taken during PXE/install (firmware client-id) BLOCKS the
            # installed OS (different client-id, same MAC) from getting its
            # RESERVED IP -> the OS falls back to a pool address, needing a manual
            # "kea dance" to recover. Scoping match-client-id = false to the
            # pxe-boot subnet keys leases/reservations on MAC only, so a fixed
            # reservation survives firmware -> installer -> installed OS.
            match-client-id = false;
          }
          // lib.attrsets.optionalAttrs (dhcp_server.pxe-boot.enable || dhcp_server.clientClasses != { }) {
            # Client classes are required at the SUBNET level (not the pool):
            # a DHCP reservation with an IP outside the pool range does not draw
            # from the pool, so a pool-level `require-client-classes` never fires
            # for reserved clients -> their offer carries no next-server /
            # boot-file-name -> UEFI/OVMF fails with "PXE-E16: No valid offer
            # received". At the subnet level it applies to pooled AND reserved
            # clients alike. Regression-tested in tests/pxe-boot.
            # To-do: Rename `require-client-classes` -> `evaluate-additional-classes` in v2.7.4+ of kea
            require-client-classes =
              (lib.optionals dhcp_server.pxe-boot.enable [
                "iPXE-${builtins.toString dhcp_server.id}"
                "iPXE-BIOS-${builtins.toString dhcp_server.id}"
                "iPXE-UEFI-${builtins.toString dhcp_server.id}"
                "UEFI (x86_64) Client-${builtins.toString dhcp_server.id}"
                "BIOS Legacy (x86_64) Client-${builtins.toString dhcp_server.id}"
                "UEFI (aarch64) Client-${builtins.toString dhcp_server.id}"
              ])
              ++ (lib.mapAttrsToList (
                localName: _: "${localName}-${builtins.toString dhcp_server.id}"
              ) dhcp_server.clientClasses);
          }
        );
      }
      // (lib.attrsets.optionalAttrs
        (dhcp_server_interface_pxeboot_enabled != [ ] || userClientClasses != [ ])
        {
          client-classes =
            (lib.lists.concatMap (
              dhcp_interface_conf:
              let
                dhcp_server = dhcp_interface_conf.dhcp.server;
                gateway = (ipv4_fn.fromCidrString dhcp_server.address).address;
                pxe-boot = dhcp_server.pxe-boot;
              in
              [
                {
                  name = "iPXE-BIOS-${builtins.toString dhcp_server.id}";
                  # To-do: Rename `only-if-required` -> `only-in-additional-list` in
                  # v2.7.4+ of kea (applies to every client-class block below too).
                  only-if-required = true;
                  test = "option[175].exists and option[93].hex == 0x0000";
                  next-server = gateway;
                  # The boot file goes in the BOOTP `file` header field, NOT in
                  # option 67 (x86 classes): Kea strips a trailing NUL from
                  # string options, and some PXE firmware copies option 67
                  # up to the first NUL, running past the name into the DHCP
                  # END marker and requesting "bootx64.efi\xff" (PXE-E23).
                  # Tested on real hardware: with only this field it boots.
                  boot-file-name = "grub.pxe";
                  option-data = [
                    {
                      name = "tftp-server-name";
                      data = gateway;
                    }
                  ];
                }

                {
                  name = "iPXE-UEFI-${builtins.toString dhcp_server.id}";
                  only-if-required = true;
                  test = "option[175].exists and option[93].hex == 0x0007";
                  next-server = gateway;
                  # BOOTP `file` header field only, see the iPXE-BIOS class.
                  # Must chain through the Microsoft-signed shim first, not
                  # grubx64.efi directly -- Secure-Boot-enabled firmware only
                  # trusts shim's cert out of the box; shim then verifies
                  # grubx64.efi against Canonical's cert before chain-loading
                  # it. See tests/pxe-boot/secure-boot.nix.
                  boot-file-name = "bootx64.efi";
                  option-data = [
                    {
                      name = "tftp-server-name";
                      data = gateway;
                    }
                  ];
                }

                {
                  name = "UEFI (x86_64) Client-${builtins.toString dhcp_server.id}";
                  only-if-required = true;
                  test = "option[93].hex == 0x0007 and not option[175].exists";

                  # next-server is required here: GRUB2 refuses to load
                  # /grub/grub.cfg without it.
                  next-server = gateway;
                  # BOOTP `file` header field only, see the iPXE-BIOS class.
                  boot-file-name = "bootx64.efi";

                  option-data = [
                    {
                      name = "tftp-server-name";
                      data = gateway;
                    }
                  ];
                }
                {
                  name = "BIOS Legacy (x86_64) Client-${builtins.toString dhcp_server.id}";
                  only-if-required = true;

                  test = "option[93].hex == 0x0000 and not option[175].exists";

                  # next-server required -- same GRUB2 requirement as the
                  # UEFI (x86_64) class above.
                  next-server = gateway;
                  # BOOTP `file` header field only, see the iPXE-BIOS class.
                  boot-file-name = "/grub.pxe";

                  option-data = [
                    {
                      name = "tftp-server-name";
                      data = gateway;
                    }
                  ];
                }

                {
                  name = "UEFI (aarch64) Client-${builtins.toString dhcp_server.id}";
                  only-if-required = true;
                  test = "option[93].hex == 0x000b and not option[175].exists";

                  # next-server required -- same GRUB2 requirement as above.
                  next-server = gateway;
                  # BOOTP `file` header field only, see the iPXE-BIOS class.
                  boot-file-name = "bootaa64.efi";

                  option-data = [
                    {
                      name = "tftp-server-name";
                      data = gateway;
                    }
                    {
                      name = "boot-file-name";
                      # Same Secure-Boot rationale as the x86_64 classes
                      # above: chain through the signed aarch64 shim, not
                      # grubaa64.efi directly.
                      data = "bootaa64.efi";
                      always-send = true;
                    }
                  ];
                }
              ]
            ) dhcp_server_interface_pxeboot_enabled)
            ++ userClientClasses;
        }
      )
      // lib.attrsets.optionalAttrs (runScriptEntries != { }) {
        hooks-libraries = [
          {
            library = "${pkgs.kea}/lib/kea/hooks/libdhcp_run_script.so";
            parameters = {
              name = "${runScriptDispatcher}";
              # "Currently, enabling synchronous calls to external
              # scripts is not supported" (Kea ARM) -- false is the
              # only value that works.
              sync = false;
            };
          }
        ];
      };
    };

  services.ntp = lib.attrsets.optionalAttrs (lib.length cfgSetDhcpServerInterfaceOnly > 0) {
    # Runs while at least one DHCP-served subnet has it enabled.
    enable = lib.any ntpServerEnabledFor cfgSetDhcpServerInterfaceOnly;

    # ntpd's default policy still answers time requests from anywhere, so a
    # subnet it must not serve gets an explicit `ignore`, not just no line.
    extraConfig = lib.strings.concatMapStringsSep "\n" (
      dhcp_interface_conf:
      let
        cidr = ipv4_fn.fromCidrString dhcp_interface_conf.dhcp.server.address;
      in
      "restrict ${cidr.network} mask ${cidr.netmask} ${
        if ntpServerEnabledFor dhcp_interface_conf then "nomodify notrap nopeer" else "ignore"
      }"
    ) cfgSetDhcpServerInterfaceOnly;
  };

  #     notnft = {
  #     };

  environment.systemPackages = [ pkgs.nftables ];

  systemd.services.systemd-networkd.environment = {
    SYSTEMD_LOG_LEVEL = "debug";
  };

  services.pimd =
    lib.attrsets.optionalAttrs
      (lib.lists.any (interface: lib.hasAttr "multicast" interface && interface.multicast) allInterfaces)
      {
        enable = true;
        settings.interfaces = lib.lists.forEach (lib.lists.filter (
          interface: lib.hasAttr "multicast" interface && interface.multicast
        ) allInterfaces) (interface: interface.name);
      };

  # pimd binds its multicast VIFs to the interfaces present when it starts and does
  # not reliably rebind when systemd-networkd recreates them (e.g. a bridge rebuilt
  # on a `nixos-rebuild switch`), which silently breaks multicast routing. Tie pimd's
  # lifecycle to systemd-networkd so it starts after networkd and is restarted together
  # with it, rebuilding its VIFs against the live interfaces.
  systemd.services.pimd = lib.mkIf config.services.pimd.enable {
    after = [ "systemd-networkd.service" ];
    partOf = [ "systemd-networkd.service" ];
  };

  services.resolved = {
    enable = true;
  }
  // lib.mkIf cfg.dns-server.enable (
    if (lib.versionAtLeast lib.trivial.release "26.05") then
      {
        settings.Resolve = {
          DNSStubListenerExtra = [
            "0.0.0.0"
          ];
          MulticastDNS = "no";
        };
      }
    else
      {
        extraConfig = ''
          DNSStubListenerExtra=0.0.0.0
          MulticastDNS=no
        '';
      }
  );

  networking = lib.optionalAttrs (cfgConfigInterface != { }) {
    useDHCP = lib.mkDefault false;

    useNetworkd = true;

    networkmanager.enable = lib.mkDefault false;
    networkmanager.unmanaged = (
      lib.lists.flatten (
        lib.lists.forEach (builtins.attrValues cfgConfigInterface) (
          interface_conf:
          (lib.lists.optional (
            interface_conf.excludeFromNetworkManager || interface_conf.dhcp != null
          ) interface_conf.name)
          ++ lib.lists.forEach interface_conf.vlans (vlan_conf: vlanName vlan_conf)
        )
        # `excludeFromNetworkManager` is part of `interfaceSharedOptions`
        # (options.nix), so bridgeInterfaces/vxlanInterfaces entries already
        # carry it -- this was previously read only from `cfgConfigInterface`,
        # silently ignoring the same option on these two.
        ++ lib.lists.forEach (lib.attrsets.attrValues cfg.bridgeInterfaces) (
          bridge_conf:
          lib.lists.optional (
            bridge_conf.excludeFromNetworkManager || bridge_conf.dhcp != null
          ) bridge_conf.name
        )
        ++ lib.lists.forEach (lib.attrsets.attrValues cfg.vxlanInterfaces) (
          vxlan_conf:
          lib.lists.optional (vxlan_conf.excludeFromNetworkManager || vxlan_conf.dhcp != null) vxlan_conf.name
        )
      )
    );

    firewall.enable = lib.mkForce false;

    nftables = {
      enable = true;
    }
    // (
      if (lib.pathExists ./netfilter.ruleset) then
        { rulesetFile = ./netfilter.ruleset; }
      else
        {
          # checkRuleset = false;
          tables."masquerade-ip-address" = {
            enable = true;
            family = "ip";
            content =
              let
                ip_masquerade_interfaces = lib.lists.filter (
                  interface_conf:
                  interface_conf.name == cfgDefaultRouteInterface
                  || (lib.hasAttr "ipMasquerade" interface_conf && interface_conf.ipMasquerade == true)
                ) allInterfaces;
              in
              # lib.debug.traceValSeq
              (lib.strings.concatMapStringsSep "\n" (x: if x == "" then "" else "  ${x}") (
                [
                  ""
                  "# Define the postrouting"
                  "chain postrouting {"
                  "  type nat hook postrouting priority 100; policy accept;"
                  "  # Masquerade rule: Replace with the IP of your default routing interface"
                ]
                ++ (lib.lists.forEach ip_masquerade_interfaces (
                  interface_conf: "  oifname ${interface_conf.name} masquerade"
                ))
                ++ [
                  "}"
                ]
              ));
          };
        }
    );
  };
})
