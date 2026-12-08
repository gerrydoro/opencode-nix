# The NixOS adapter.
#
# Options in, one systemd unit per server instance out.  Every decision about
# *what* runs lives in ./service-plan.nix; this file only knows how to emit
# that decision as a unit.  Keeping the split sharp is what lets the plan be
# evaluated on its own, without a system closure.
#
# The server runs as an account that already exists, and shares that account's
# $HOME with the clients that connect to it.  That sharing is the point: a
# session lives in one SQLite file owned by whichever server a client talks to,
# so two servers over two homes are two sets of sessions that never meet, and
# two servers over one home corrupt it.  There is exactly one server, and
# everything else is discovery.

{
  config,
  lib,
  pkgs,
  ...
}:

with lib;

let
  cfg = config.services.opencode;
  plan = import ./service-plan.nix { inherit lib; };

  # This module targets opencode 2.x and nothing else, so a package older
  # than 2.0 is rejected here rather than allowed to run a command line it
  # cannot parse. The failure is at evaluation, where the message can name
  # the offending package, instead of a unit that exits 1 and crash-loops.
  #
  # The known incompatibilities are all fatal, not degraded:
  #
  #   log level   1.x: "DEBUG" | "INFO" | "WARN" | "ERROR"
  #               2.x: "all" | "trace" | "debug" | "info" | "warn" |
  #                    "warning" | "error" | "fatal" | "none"
  #   mDNS        1.x: --mdns, --mdns-domain. 2.x removed both flags
  #               entirely; passing either exits 1 with "Unrecognized flag".
  requireOpenCode2 =
    package:
    assert
      lib.isDerivation package
      || throw "services.opencode.package: expected a derivation, got ${builtins.typeOf package}.";
    let
      version = package.version or null;
      name = package.name or package.pname or "the opencode package";
    in
    if version == null then
      throw "services.opencode.package: cannot read a version from ${name}, so 2.x compliance cannot be checked. This module requires opencode 2.x."
    else
      let
        major = lib.versions.major version;
      in
      if lib.toInt major < 2 then
        throw "services.opencode.package: ${name} is opencode ${version}, but this module requires opencode 2.x or newer. opencode 1.x takes a different --log-level vocabulary and still supports --mdns, both of which 2.x removed."
      else
        package;

  mkPackage = requireOpenCode2 cfg.package;

  mkPlan =
    n: s:
    plan.mkServicePlan {
      name = n;
      options = s;
    };

  # Only enabled instances take part: a disabled one is inert, so its
  # misconfiguration must not block the build.
  enabled = filterAttrs (n: s: s.enable) cfg.servers;

  # Directives the module always wins on. Everything else in the unit is the
  # caller's to set through serviceConfig, so the forced set is stated once,
  # here, rather than implied by a merge order.
  #
  # `Restart` is NOT in this set: it belongs to the first (defaults) block so
  # a caller can override it, as it always could.
  #
  # `Group` is not here either. An empty `group` means the unit omits it and
  # systemd uses the account's own primary group, which is the right answer
  # far more often than a group this module would have to invent.
  forcedDirectives = {
    Type = "exec";
    ExecStartPre = [ "" ];
    User = null;
    ExecStart = null;
    Environment = null;
  };
in
{
  options.services.opencode = {
    package = mkOption {
      type = types.package;
      default = pkgs.opencode;
      description = ''
        opencode package used to run every server instance. Must be opencode
        2.x or newer: the generated command line and log levels are 2.x
        vocabulary, and an older package fails evaluation rather than
        crashing the unit.

        This derivation must be the *same one* the clients on this machine
        run, and not merely the same version. A build stamps a channel into
        the binary, and the channel names the registration file the server
        writes and the one its clients read. A `latest` client looks for
        `service.json`; a `prod` server writes `service-prod.json`. The
        client finds nothing, concludes no server exists, and starts one of
        its own -- against the same database file the first server already
        has open, because that name is channel-independent. Nothing errors.
        The two servers simply diverge, and whichever writes last wins.

        The same reasoning applies to the schema: opencode runs its SQLite
        migrations on startup and does not tolerate a schema newer than the
        code writing to it. A server one minor behind its client fails every
        prompt with a NOT NULL constraint violation on `session_message.seq`.
      '';
    };

    # Machine-wide opencode configuration. opencode reads /etc/opencode as a
    # managed settings source, which loads last and so outranks every other
    # layer, including the account's own configuration directory.
    settings = mkOption {
      type = types.attrs;
      default = { };
      example = {
        model = "anthropic/claude-sonnet-4-20250514";
      };
      description = ''
        opencode configuration for this machine, written as JSONC to
        `/etc/opencode/opencode.jsonc` from the store.

        Two consequences of that location are worth stating. It applies to
        every opencode process on the machine, clients included, not only to
        the server this module starts. And it is a *managed* source, so it
        overrides the account's own `~/.config/opencode`, project
        configuration and `OPENCODE_CONFIG_CONTENT` rather than sitting
        beneath them.

        The file stays read-only on purpose. It is a configuration source,
        not a directory the server writes to: the runtime state -- the
        generated password, the registration -- belongs to the account and
        lives under its own `$XDG_CONFIG_HOME` and `$XDG_STATE_HOME`.
      '';
    };

    # Defaults for every server option. An instance that does not set an
    # option inherits it from here, so "one rule for shared defaults" holds
    # across the whole interface instead of the three options that used to
    # reach through to it.
    defaultOptions = {
      port = mkOption {
        type = types.int;
        default = 4096;
        description = "Default HTTP listen port for all server instances.";
      };

      bindHost = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Default network interface for all server instances.";
      };

      corsOrigins = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Default CORS origins for all server instances.";
      };

      logLevel = mkOption {
        type = types.str;
        default = "";
        description = ''
          Default log level for all server instances. Empty string uses
          opencode's default (info). Accepted values, case-insensitively:
          all, trace, debug, info, warn, warning, error, fatal, none.

          Anything else fails evaluation rather than the unit: opencode
          rejects an unknown level with an InvalidValue error, which
          crash-loops the service.
        '';
      };

      printLogs = mkOption {
        type = types.bool;
        default = false;
        description = "Default stderr logging for all server instances.";
      };

      extraEnv = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Default extra environment for all server instances.";
      };
    };

    servers = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            enable = mkOption {
              type = types.bool;
              default = false;
              description = "Whether to enable this opencode server instance.";
            };

            port = mkOption {
              type = types.int;
              default = cfg.defaultOptions.port;
              description = "HTTP listen port.";
            };

            bindHost = mkOption {
              type = types.str;
              default = cfg.defaultOptions.bindHost;
              description = "Network interface to bind to.";
            };

            corsOrigins = mkOption {
              type = types.listOf types.str;
              default = cfg.defaultOptions.corsOrigins;
              description = "Allowed CORS origins for this server.";
            };

            user = mkOption {
              type = types.nonEmptyStr;
              description = ''
                Account the server runs as. It must already exist; the module
                creates neither an account nor a group.

                This is the account whose `$HOME` decides where the database,
                the registration file and the service configuration live, so
                it must be the account whose sessions you want to see. Run it
                as a service account and the server keeps its own private
                state that no client on the machine will ever find.
              '';
            };

            group = mkOption {
              type = types.str;
              default = "";
              description = ''
                Group the server runs as. Empty, the default, omits
                `Group=` and lets systemd use the account's primary group.
              '';
            };

            logLevel = mkOption {
              type = types.str;
              default = cfg.defaultOptions.logLevel;
              description = ''
                Log level: all, trace, debug, info, warn, warning, error,
                fatal, or none. Empty string uses opencode's default (info).
              '';
            };

            printLogs = mkOption {
              type = types.bool;
              default = cfg.defaultOptions.printLogs;
              description = "Print logs to stderr (captured by systemd journal).";
            };

            extraEnv = mkOption {
              type = types.attrsOf types.str;
              default = cfg.defaultOptions.extraEnv;
              description = "Extra environment variables for this server.";
            };

            serviceConfig = mkOption {
              type = types.attrs;
              default = { };
              description = ''
                Custom systemd service directives, merged under the ones the
                module forces. Any directive may be set; the following are
                always taken from the module and cannot be overridden:

                `Type`, `ExecStartPre`, `User`, `ExecStart` and `Environment`.

                Commonly useful here: `After`, `Wants`, `Requires`,
                `Restart`, `RestartSec`, `SupplementaryGroups`,
                `MemoryMax`, `Nice`, `IOSchedulingClass`.

                `Restart` defaults to `on-failure`, which is what keeps a
                client that stops the server -- `opencode service stop`, or
                any `opencode service set` -- from leaving the machine
                without one. It does not restart a clean exit, and the
                server exits cleanly when it finds another server already
                registered on its port, so `always` would restart-loop
                against that case instead of fixing it.
              '';
            };
          };
        }
      );
      default = { };
      description = "Named opencode server instances.";
    };
  };

  config = {
    assertions = mkIf (cfg.servers != { }) (
      concatMap (s: s.assertions) (mapAttrsToList (n: s: mkPlan n s) enabled)
    );

    environment.etc = mkIf (cfg.settings != { }) {
      "opencode/opencode.jsonc".source = pkgs.writeText "opencode.json" (builtins.toJSON cfg.settings);
    };

    systemd.services = mapAttrs' (
      n: s:
      let
        p = mkPlan n s;
        # The command line is composed here, from the package the caller chose
        # and that the version gate just validated, so the plan never picks a
        # package of its own.
        command = "${mkPackage}/bin/opencode ${escapeShellArgs p.argv}";
      in
      lib.nameValuePair "opencode-${n}" {
        description = p.description;
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];

        # `Restart` and the other caller-serviceable defaults sit in the first
        # block only, so `serviceConfig` can override them.
        serviceConfig = {
          Type = "exec";
          ExecStartPre = [ "" ];
          Restart = "on-failure";
        }
        // s.serviceConfig
        // forcedDirectives
        // {
          User = s.user;
          ExecStart = command;

          Environment = p.env ++ [ "PATH=/run/current-system/sw/bin" ];
        }
        // optionalAttrs (s.group != "") {
          Group = s.group;
        };
      }
    ) enabled;
  };
}
