# The service plan.
#
# Everything that decides *what* a server instance runs, expressed as plain
# data: the argument list, the environment, and the assertions that must hold.
#
# The unit runs `serve --service`, and that flag is the point of the whole
# module rather than one option among others. `serve` on its own never writes a
# registration file, so a client discovers nothing, spawns a server of its own,
# and opens the same database file a second time. Two processes over one SQLite
# file have no cross-process lock and no shared notion of who owns a session,
# which is a silent corruption rather than a visible error.
#
# There is no password here, deliberately. `--service` reads one from the
# user's own service configuration, generates it on first start, and publishes
# it to clients through the registration file that it owns and that file
# guards at 0600. A password this module supplied would have to live in the
# unit file, which is world-readable.
#
# Targets opencode 2.x only. The CLI's argument vocabulary, the log levels
# and the absence of the 1.x mDNS flags are all 2.x facts, and the adapter
# rejects any package older than 2.0. There is no compatibility layer for
# 1.x, so a spelling that only 1.x accepted is an error here, not something
# to translate.
#
# The plan is deliberately free of systemd, of the package, and of nixpkgs
# module machinery. The adapter in `default.nix` reads the plan and emits a
# unit. Depth sits here, so the adapter stays thin.
#
# Interface:
#
#   mkArgv options      -> [ "serve" "--service" "--port" ... ]
#
#   mkServicePlan { name, options }
#     -> { description, argv, env, assertions }

{ lib }:

let
  inherit (lib)
    concatMap
    optional
    toLower
    toString
    ;

  # opencode 2.x accepts exactly these, in lower case. An empty value means
  # "omit the flag" and leaves opencode at its own default.
  logLevels = [
    "all"
    "trace"
    "debug"
    "info"
    "warn"
    "warning"
    "error"
    "fatal"
    "none"
  ];

  mkLogLevelArg =
    name: level:
    if level == "" then
      [ ]
    else
      let
        normalised = toLower level;
      in
      if builtins.elem normalised logLevels then
        [
          "--log-level"
          normalised
        ]
      else
        # opencode rejects anything else with an InvalidValue error and a
        # crash-looping unit, so fail here instead, where the message can
        # name the caller and the accepted values.
        builtins.throw
          "services.opencode.servers.${name}.logLevel: \"${level}\" is not a log level opencode 2.x accepts. Use one of ${toString logLevels}, case-insensitively, or \"\" for opencode's default.";

  # The argument list, in the order the unit must see it. Every element is a
  # separate entry, so the adapter joins them with escapeShellArgs and a
  # value containing a space stays one argument.
  #
  # `--service` selects the mode that registers the server. The explicit
  # --port and --hostname outrank anything saved in the user's service
  # configuration, so the unit keeps listening where the options say.
  #
  # opencode 2.x's `serve` accepts --hostname, --port, --cors, --service,
  # --stdio and --print-logs. The mDNS flags of 1.x are gone; a server that
  # sets mdns would exit 1 with "Unrecognized flag", so they are not emitted.
  mkArgv =
    name: options:
    [
      "serve"
      "--service"
      "--port"
      (toString options.port)
      "--hostname"
      options.bindHost
    ]
    ++ mkLogLevelArg name options.logLevel
    ++ optional options.printLogs "--print-logs"
    ++ concatMap (o: [
      "--cors"
      o
    ]) options.corsOrigins;
in
{
  mkServicePlan =
    { name, options }:
    {
      description = "OpenCode Server: ${name}";

      argv = mkArgv name options;

      # Ordered environment variables, minus PATH: the adapter appends
      # PATH=/run/current-system/sw/bin last so MCP servers can find nix, and
      # nothing the caller sets can override it.
      #
      # No XDG variable is set. The unit runs as an existing account, so
      # systemd gives it that account's $HOME, and every XDG base directory
      # resolves under it -- which is what puts the database, the registration
      # file and the service configuration where the account's own clients
      # look for them. Redirecting any of them away from $HOME is what would
      # put the server and its clients in different worlds.
      env = map (k: "${k}=${options.extraEnv.${k}}") (builtins.attrNames options.extraEnv);

      # Failing loudly beats a unit that starts and quietly serves nothing.
      assertions = [
        {
          assertion = options.port >= 1 && options.port <= 65535;
          message = "services.opencode.servers.${name}.port must be between 1 and 65535";
        }
      ];
    };
}
