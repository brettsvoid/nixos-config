# agent-home: a personal git repo of plain markdown that agents work from,
# cloned by hand to ~/agent-home. Where it lives and how it syncs stay in the
# repo itself; this module only wires a host up to an existing clone.
#
# Off by default. `local.agentHome.enable = true` turns on:
#   - ~/agent-home/bin/sync every 5 minutes (launchd on macOS, a systemd user
#     timer elsewhere). Agent-neutral: it runs whether or not an agent does.
#   - ~/.claude/skills/<name> linked to the repo's skills, out of the store,
#     so an edit there needs no rebuild.
#   - An import of me.md, from the Wiki/ folder of the Obsidian vault, at the
#     end of the global CLAUDE.md. A host without the vault skips it quietly.
#   - On macOS, bin/sync also commits and pushes the Obsidian vault every 5
#     minutes. Syncthing moves the vault between devices; git runs on the Mac.
#   - A Claude Code SessionStart hook that, while ~/agent-home is missing,
#     tells Claude to walk through the clone and the rest of the setup.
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

      # bin/sync calls git (and ssh through it), hostname, date and tr.
      # macOS takes ssh and hostname from /usr/bin: nixpkgs' ssh rejects the
      # Apple-only `UseKeychain` in ~/.ssh/config.local, and its darwin
      # hostname drags ~280 MiB of bootstrap tools into the closure.
      path = lib.makeBinPath (
        [
          pkgs.git
          pkgs.coreutils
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

      # Kept generic: the Hub's address and the per-host checklist live in
      # the repo, not in this public file.
      setupMessage = builtins.toJSON {
        systemMessage = "agent-home is switched on for this host, but ~/agent-home is not cloned yet. Ask Claude to finish the setup.";
        hookSpecificOutput = {
          hookEventName = "SessionStart";
          additionalContext = lib.concatStringsSep "\n" [
            "AGENT-HOME SETUP: before other work, tell Brett that agent-home is switched on for this host but ~/agent-home is not cloned, and offer to walk through the setup together:"
            "1. Make this host's key: ssh-keygen -t ed25519 -N '' -C \"agent-home@$(hostname)\" -f ~/.ssh/agent-home. Have Brett show the .pub file and add it, prefixed with `restrict `, to the Hub's git user."
            "2. Ask Brett for the Hub's clone URL. Add the Hub's host key to ~/.ssh/known_hosts once Brett confirms its fingerprint."
            "3. git clone -c core.sshCommand='ssh -i ~/.ssh/agent-home -o IdentitiesOnly=yes' <url> ~/agent-home"
            "4. Read ~/agent-home/.scratch/agent-home-build/issues/05-clients.md, finish its open items for this host, and record the results there."
          ];
        };
      };

      # A stable command (no store path), so re-adding it on every switch
      # finds the same entry and does not duplicate it.
      setupHook = {
        hooks = [
          {
            type = "command";
            command = ''[ -d "$HOME/agent-home/.git" ] || cat "$HOME/.claude/hooks/agent-home-setup.json"'';
          }
        ];
      };

      # Appended to SessionStart in settings.json, not merged by
      # apps-claude-code: its merge replaces arrays, which would drop the
      # SessionStart hooks other tools write there.
      # shortcut: the entry stays after the switch is turned off; remove it by
      # hand then.
      addSetupHook = pkgs.writeShellScript "agent-home-add-setup-hook" ''
        set -euo pipefail

        live="${config.home.homeDirectory}/.claude/settings.json"
        if ! ${lib.getExe pkgs.jq} -e . "$live" >/dev/null 2>&1; then
            echo "agent-home: $live is missing or not valid JSON — setup hook not added." >&2
            exit 0
        fi

        tmp="$(mktemp "$live.XXXXXX")"
        ${lib.getExe pkgs.jq} --argjson e ${lib.escapeShellArg (builtins.toJSON setupHook)} \
          '.hooks.SessionStart = (((.hooks.SessionStart // []) - [$e]) + [$e])' "$live" >"$tmp"
        mv -f "$tmp" "$live"
        chmod 644 "$live"
      '';
    in
    {
      options.local.agentHome.enable = lib.mkEnableOption "the agent-home sync timer, skill links and me.md import";

      config = lib.mkIf cfg.enable (
        lib.mkMerge [
          {
            home.file =
              lib.listToAttrs (
                map (
                  name:
                  lib.nameValuePair ".claude/skills/${name}" {
                    source = config.lib.file.mkOutOfStoreSymlink "${repo}/skills/${name}";
                  }
                ) skills
              )
              // {
                ".claude/hooks/agent-home-setup.json".text = setupMessage;
              };

            # After apps-claude-code has merged settings.json.
            home.activation.agentHomeSetupHook = lib.hm.dag.entryAfter [ "claudeCodeSettings" ] ''
              $DRY_RUN_CMD ${addSetupHook}
            '';

            # Appended to the CLAUDE.md that apps-claude-code declares. The
            # space must be escaped, or Claude Code skips the import.
            programs.claude-code.context = lib.mkAfter ''
              @~/Documents/Obsidian\ Vault/Wiki/me.md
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

            # shortcut: the vault's git lives on the MacBook only, the one Mac
            # with this switch on; give it its own switch if another Mac gets it.
            launchd.agents.obsidian-vault-sync = {
              enable = true;
              config = {
                ProgramArguments = [
                  "${repo}/bin/sync"
                  "${config.home.homeDirectory}/Documents/Obsidian Vault"
                ];
                EnvironmentVariables.PATH = "${path}:/usr/bin:/bin";
                StartInterval = 300;
                RunAtLoad = true;
                ProcessType = "Background";
                StandardOutPath = "${config.home.homeDirectory}/Library/Logs/obsidian-vault-sync.log";
                StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/obsidian-vault-sync.log";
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
