# agent-home: a personal git repo of plain markdown that agents work from,
# cloned by hand to ~/agent-home. Where it lives and how it syncs stay in the
# repo itself; this module only wires a host up to an existing clone.
#
# Off by default. `local.agentHome.enable = true` turns on:
#   - ~/agent-home/bin/sync every 5 minutes (launchd on macOS, a systemd user
#     timer elsewhere). Agent-neutral: it runs whether or not an agent does.
#   - ~/.claude/skills/<name> linked to the repo's skills, out of the store,
#     so an edit there needs no rebuild.
#   - An import of the repo's wiki/me.md at the end of the global CLAUDE.md.
#
# Before the first clone the timer just fails every 5 minutes and the links
# dangle; both start working once ~/agent-home exists.
_: {
  flake.modules.homeManager.apps-agent-home =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.local.agentHome;
      repo = "${config.home.homeDirectory}/agent-home";

      # bin/sync calls git (and ssh through it), hostname, date, tr and xargs.
      # macOS takes ssh and hostname from /usr/bin: nixpkgs' ssh rejects the
      # Apple-only `UseKeychain` in ~/.ssh/config.local, and its darwin
      # hostname drags ~280 MiB of bootstrap tools into the closure.
      path = lib.makeBinPath (
        [
          pkgs.git
          pkgs.coreutils
          pkgs.findutils
        ]
        ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
          pkgs.openssh
          pkgs.hostname
        ]
      );

      # shortcut: names are listed, not read from the repo (pure eval cannot
      # see ~/agent-home), so a new skill there also needs a line here.
      skills = [
        "wiki-ingest"
        "wiki-query"
        "wiki-lint"
      ];
    in
    {
      options.local.agentHome.enable = lib.mkEnableOption "the agent-home sync timer, skill links and wiki/me.md import";

      config = lib.mkIf cfg.enable (
        lib.mkMerge [
          {
            home.file = lib.listToAttrs (
              map (
                name:
                lib.nameValuePair ".claude/skills/${name}" {
                  source = config.lib.file.mkOutOfStoreSymlink "${repo}/skills/${name}";
                }
              ) skills
            );

            # Appended to the CLAUDE.md that apps-claude-code declares.
            programs.claude-code.context = lib.mkAfter ''
              @~/agent-home/wiki/me.md
            '';
          }

          (lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
            launchd.agents.agent-home-sync = {
              enable = true;
              config = {
                ProgramArguments = [ "${repo}/bin/sync" ];
                EnvironmentVariables.PATH = "${path}:/usr/bin:/bin";
                StartInterval = 300;
                RunAtLoad = true;
                ProcessType = "Background";
                StandardOutPath = "${config.home.homeDirectory}/Library/Logs/agent-home-sync.log";
                StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/agent-home-sync.log";
              };
            };
          })

          (lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
            systemd.user.services.agent-home-sync = {
              Unit.Description = "Sync ~/agent-home with its hub";
              Service = {
                Type = "oneshot";
                ExecStart = "${repo}/bin/sync";
                Environment = [ "PATH=${path}" ];
              };
            };
            systemd.user.timers.agent-home-sync = {
              Unit.Description = "Sync ~/agent-home every 5 minutes";
              Timer = {
                OnCalendar = "*:0/5";
                Persistent = true;
              };
              Install.WantedBy = [ "timers.target" ];
            };
          })
        ]
      );
    };
}
