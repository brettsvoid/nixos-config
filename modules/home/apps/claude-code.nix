# Claude Code — Anthropic's agentic CLI. https://claude.com/claude-code
#
# This module owns the config, not the binary. The binary is upstream's native
# build, installed once by its own installer (into
# ~/.local/share/claude/versions, launcher ~/.local/bin/claude) and
# self-updating from then on. A nixpkgs copy would lag behind it, and
# ~/.local/bin is ahead of the nix profile on PATH anyway. NixOS hosts must
# also import the nixos half below (nix-ld).
#
# Not managed: the runtime state Claude Code writes under ~/.claude
# (sessions/, projects/, history.jsonl, .credentials.json, plugins/,
# statsig/, todos/).
{ inputs, ... }:
{
  # The native Linux build is a generic glibc binary (interpreter
  # /lib64/ld-linux-x86-64.so.2; needs only libc, libm, libdl, libpthread and
  # librt). NixOS has only a stub loader at that path, so without nix-ld the
  # installer and every self-update would fetch a binary that cannot run.
  # nix-ld sets NIX_LD for login sessions only, but falls back to the same
  # loader without it (nix-ld 2.0.6, src/main.rs), so the install also works
  # from home-manager's activation service.
  flake.modules.nixos.apps-claude-code = {
    programs.nix-ld.enable = true;
  };

  flake.modules.homeManager.apps-claude-code =
    {
      config,
      lib,
      pkgs,
      osConfig ? { },
      ...
    }:
    let
      configDir = "${config.home.homeDirectory}/.claude";
      nativeBin = "${config.home.homeDirectory}/.local/bin/claude";

      jq = lib.getExe pkgs.jq;

      # Whether this host imports apps-worktrunk. The status line and the
      # worktrunk plugin below both call `wt`.
      hasWorktrunk = lib.any (p: lib.getName p == "worktrunk") config.home.packages;

      # ─── Context7 ──────────────────────────────────────────────────────
      # A host that declares age.secrets.docs-lookup-token (a Context7 API
      # key, from nix-secrets) gets its own user-scope MCP entry that sends
      # the key. Elsewhere the keyless context7 plugin stands in, on the
      # anonymous rate limit. The plugin's .mcp.json sets no headers, so it
      # cannot carry a key.
      docsKeyPath = osConfig.age.secrets.docs-lookup-token.path or null;
      hasDocsKey = docsKeyPath != null;

      # Claude Code runs a headersHelper on every connection and merges the
      # JSON object it prints into the request headers. Reading the file here
      # keeps the key out of the store and out of every process's env.
      docsHeaders = pkgs.writeShellScript "context7-headers" ''
        exec ${jq} -cn --rawfile k ${lib.escapeShellArg (toString docsKeyPath)} \
          '{Authorization: ("Bearer " + ($k | rtrimstr("\n")))}'
      '';

      # Same URL as the plugin's server, less its ?client= tag.
      docsServer = {
        type = "http";
        url = "https://mcp.context7.com/mcp";
        headersHelper = "${docsHeaders}";
      };

      # ─── user-scope MCP servers ────────────────────────────────────────
      # They live in ~/.claude.json, which Claude Code rewrites constantly,
      # so local.claudeCode.mcpServers is merged in on activation like
      # settings.json, never linked. context7 is dropped first, so a host that
      # loses the secret falls back to the plugin cleanly; other servers stay
      # until removed by hand (`claude mcp remove -s user <name>`).
      mcpServersJson = builtins.toJSON config.local.claudeCode.mcpServers;

      mergeMcp = pkgs.writeShellScript "claude-code-merge-mcp" ''
        set -euo pipefail

        live="${config.home.homeDirectory}/.claude.json"
        [ -s "$live" ] || printf '{}\n' >"$live"

        if ! ${jq} -e . "$live" >/dev/null 2>&1; then
            echo "claude-code: $live is not valid JSON — leaving it untouched." >&2
            exit 0
        fi

        tmp="$(mktemp "$live.XXXXXX")"
        ${jq} --argjson s ${lib.escapeShellArg mcpServersJson} \
          '.mcpServers = ((.mcpServers // {}) | del(.context7)) + $s' "$live" >"$tmp"
        chmod 600 "$tmp"
        mv -f "$tmp" "$live"
      '';

      # ─── status line without worktrunk ─────────────────────────────────
      # The model and context-gauge cells of worktrunk's status line, e.g.
      # `Opus 5.5 (1M context)  🌕 44%`, matching format_context_gauge in
      # worktrunk's src/commands/statusline.rs: the moon comes from the
      # percentage clamped to 0–100 and truncated; the number is the unclamped
      # value rounded half to even (Rust's {:.0}, and printf's). Before the
      # first reply there is no used_percentage, so the gauge is left out.
      modelAndGauge = pkgs.writeShellScript "claude-code-statusline" ''
        export LC_NUMERIC=C

        {
          IFS= read -r model
          IFS= read -r moon
          IFS= read -r pct
        } < <(${jq} -r '
          (.model.display_name // ""),
          (.context_window.used_percentage as $p
            | if $p == null then "", ""
              else
                ($p | if . < 0 then 0 elif . > 100 then 100 else . end | floor) as $c
                | (if $c <= 51 then "🌕"
                   elif $c <= 77 then "🌔"
                   elif $c <= 90 then "🌓"
                   elif $c <= 97 then "🌒"
                   else "🌑" end),
                  $p
              end)
        ')

        cells=()
        [ -n "$model" ] && cells+=("$model")
        [ -n "$moon" ] && cells+=("$moon $(printf '%.0f' "$pct")%")

        # Two spaces between cells, as worktrunk joins them.
        out=""
        for cell in "''${cells[@]}"; do
          out+="''${out:+  }$cell"
        done
        printf '%s\n' "$out"
      '';

      # Either line above, with the effort level as a cell before the gauge
      # and the context's token count after its percentage
      # (`Opus 5.5  medium  🌕 14% 135k`). total_input_tokens is the last
      # response's input side (uncached + cache-written + cache-read), the
      # same count used_percentage is taken from; absent before the first
      # reply, when there is no gauge and the effort goes last instead.
      # effort is absent on models without effort support.
      statusLineScript = pkgs.writeShellScript "claude-code-statusline-tokens" ''
        input="$(cat)"
        {
          IFS= read -r effort
          IFS= read -r tokens
        } < <(${jq} -r '(.effort.level // ""),
          (.context_window.total_input_tokens // ""
            | if . == "" then . elif . >= 1000 then "\(. / 1000 | round)k" else tostring end)' <<<"$input")
        printf '%s' "$input" \
          | ${if hasWorktrunk then "wt list statusline --format=claude-code" else modelAndGauge} \
          | ${lib.getExe pkgs.gawk} -v e="$effort" -v t="$tokens" '
              NR == 1 {
                if (e != "") {
                  # The gauge cell, `<moon> <pct>%`, is last; cells are joined by two spaces.
                  if (match($0, /  [^ ]+ -?[0-9]+%$/)) $0 = substr($0, 1, RSTART - 1) "  " e substr($0, RSTART)
                  else $0 = $0 "  " e
                }
                if (t != "") $0 = $0 " " t
              }
              1'
      '';

      # ─── settings.json ────────────────────────────────────────────────
      # Not `programs.claude-code.settings`: that symlinks in a read-only
      # store file, and Claude Code saves settings by writing a temp file
      # beside the target and renaming it over, so every write (`/config`,
      # `/plugin`, "always allow") fails with EACCES. Instead the file stays
      # real and writable, and these keys are merged over it on every
      # activation (see mergeSettings). A key declared here reverts on the
      # next rebuild if changed from inside Claude; delete it here to make it
      # machine-local.
      settings = {
        env = {
          ENABLE_TOOL_SEARCH = "auto:0";

          # Uncomment to pin effort for every session; `/effort` then reports
          # "Not applied" and changes nothing. This env var is the only way
          # to get `max`: settings.effortLevel accepts low | medium | high |
          # xhigh and silently drops anything else.
          # CLAUDE_CODE_EFFORT_LEVEL = "xhigh";
        };

        permissions = {
          # Read-only inspection, pre-approved. Anything that mutates state is
          # left to prompt. Not find, fd or bat: `find -exec`, `fd -x` and
          # `bat --pager` run any command.
          allow = [
            "Bash(cat:*)"
            "Bash(grep:*)"
            "Bash(ls:*)"
          ];
          deny = [
            "AskUserQuestion"
            "CronCreate"
            "CronDelete"
            "CronList"
          ];
          defaultMode = "auto";
        };

        # worktrunk's status line (branch, worktree and merge state, then
        # model and context gauge). Without `wt` it would render an error
        # line, so those hosts get modelAndGauge above.
        statusLine = {
          type = "command";
          command = "${statusLineScript}";
        };

        # Declared so a fresh machine comes up with these plugins on. The
        # marketplace clone under ~/.claude/plugins stays runtime state,
        # fetched on first use from the source registered here.
        #
        # The worktrunk plugin only where `wt` exists: all its hooks call it,
        # and its WorktreeCreate hook replaces Claude's own worktree creation
        # with `wt switch --create`, so without `wt`, `--worktree` would break.
        #
        # context7 is Upstash's library-docs MCP server; the plugin only
        # where there is no API key (see Context7 above). impeccable is Paul Bakaus's frontend-design skill; its
        # plugin also adds agents and SessionStart, PostToolUse (Edit|Write)
        # and Stop hooks that run its own engine. ponytail is Dietrich
        # Gebert's "do less" coding mode; its SessionStart, SubagentStart and
        # UserPromptSubmit hooks run `node`, so hosts need apps-fnm.
        enabledPlugins = {
          "rust-analyzer-lsp@claude-plugins-official" = true;
          "typescript-lsp@claude-plugins-official" = true;
          "context7@claude-plugins-official" = !hasDocsKey;
          "impeccable@impeccable" = true;
          "ponytail@ponytail" = true;
        }
        // lib.optionalAttrs hasWorktrunk {
          "worktrunk@worktrunk" = true;
        };
        extraKnownMarketplaces = {
          impeccable.source = {
            source = "github";
            repo = "pbakaus/impeccable";
          };
          ponytail.source = {
            source = "github";
            repo = "DietrichGebert/ponytail";
          };
        }
        // lib.optionalAttrs hasWorktrunk {
          worktrunk.source = {
            source = "github";
            repo = "max-sixty/worktrunk";
          };
        };

        # `/config` toggles: shared preferences, not machine facts.
        # The default effort; xhigh is the most this key accepts (see
        # CLAUDE_CODE_EFFORT_LEVEL above).
        effortLevel = "xhigh";
        tui = "fullscreen";
        agentPushNotifEnabled = true;
        skipAutoPermissionPrompt = true;

        # The self-updater's channel: latest | stable | rc (unset means
        # latest). Declared because the installer writes the channel it was
        # bootstrapped with; installNative passes `latest` to match.
        autoUpdatesChannel = "latest";
      };

      settingsJson = (pkgs.formats.json { }).generate "claude-code-settings.json" settings;

      # Merge, not overwrite: `.[0] * .[1]` is jq's recursive object merge,
      # right-hand side winning, so keys Claude wrote that are not declared
      # above (theme, onboarding flags) survive. Arrays are replaced wholesale,
      # as wanted for permissions.allow.
      #
      # Deleting a key here does not delete it from the live file; remove it
      # by hand on each machine.
      mergeSettings = pkgs.writeShellScript "claude-code-merge-settings" ''
        set -euo pipefail

        live="${configDir}/settings.json"
        mkdir -p "${configDir}"

        # A symlink here is a leftover from `programs.claude-code.settings`;
        # it points into the store, so replace it with a real file.
        if [ -L "$live" ]; then
            rm -f "$live"
        fi

        [ -s "$live" ] || printf '{}\n' >"$live"

        if ! ${jq} -e . "$live" >/dev/null 2>&1; then
            echo "claude-code: $live is not valid JSON — leaving it untouched." >&2
            exit 0
        fi

        tmp="$(mktemp "$live.XXXXXX")"
        ${jq} -s '.[0] * .[1]' "$live" ${settingsJson} >"$tmp"
        mv -f "$tmp" "$live"
        chmod 644 "$live"
      '';

      # ─── third-party skill collections ────────────────────────────────
      # mattpocock/skills nests skills as skills/<bucket>/<name>/SKILL.md, the
      # bucket being a maturity tier (engineering, in-progress, …); Claude Code
      # wants the leaf directories, flat. Buckets are discovered, so a skill
      # moving between them needs no edit here, but a rev bump can add or
      # remove skills on its own, which is why flake.nix pins the rev by hand.
      subdirs = dir: lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir);

      flattenBuckets =
        root:
        lib.concatMapAttrs (
          bucket: _: lib.mapAttrs (name: _: "${root}/${bucket}/${name}") (subdirs "${root}/${bucket}")
        ) (subdirs root);

      # pstack keeps its skills flat, skills/<name>/SKILL.md. Its tdd and
      # teach share names with mattpocock's; it is merged before them, so
      # mattpocock's win. No pstack skill runs either; only poteto-help's menu
      # lists them, and those entries open mattpocock's.
      pstackSkills = lib.mapAttrs (name: _: "${inputs.pstack}/skills/${name}") (
        subdirs "${inputs.pstack}/skills"
      );

      # Spawned by name: poteto-mode delegates to poteto-agent, no-comments to
      # comment-sicko.
      pstackAgents = lib.mapAttrs' (
        file: _: lib.nameValuePair (lib.removeSuffix ".md" file) "${inputs.pstack}/agents/${file}"
      ) (builtins.readDir "${inputs.pstack}/agents");

      # Local skills last: `//` lets the right-hand side win, so a skill in
      # claude/skills always beats a third-party one of the same name.
      localSkills = lib.mapAttrs (name: _: ./claude/skills + "/${name}") (subdirs ./claude/skills);

      # Upstream's installer. Runs once (the binary is the guard); after that
      # Claude Code updates itself. It reaches the network during activation,
      # which beats an undeclared manual step on every new machine.
      #
      # https://claude.ai/install.sh redirects to
      # downloads.claude.ai/claude-code-releases/bootstrap.sh, which installs
      # under $HOME only and refuses to run under sudo.
      installNative = pkgs.writeShellScript "claude-code-install-native" ''
        set -euo pipefail

        if [ -e "${nativeBin}" ]; then
          exit 0
        fi

        # The installer needs curl or wget on PATH, and home-manager's
        # activation PATH has neither. zstd is optional; with it the
        # installer fetches the compressed binary.
        export PATH="${
          lib.makeBinPath [
            pkgs.curl
            pkgs.zstd
          ]
        }:$PATH"

        echo "claude-code: no native install at ${nativeBin}, bootstrapping…"
        # `latest`, matching autoUpdatesChannel above.
        curl -fsSL https://claude.ai/install.sh | ${pkgs.bash}/bin/bash -s latest
      '';
    in
    {
      options.local.claudeCode.mcpServers = lib.mkOption {
        type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
        default = { };
        description = "User-scope MCP servers merged into ~/.claude.json on activation, by name.";
      };

      config = {
        local.claudeCode.mcpServers = lib.mkIf hasDocsKey { context7 = docsServer; };

        programs.claude-code = {
          enable = true;

          # No nix-managed binary (see the header); `enable` only switches on
          # the config half of the module.
          package = null;

          # ~/.claude/CLAUDE.md — the global instruction file, prepended to
          # every session on every project.
          context = ./claude/CLAUDE.md;

          # ~/.claude/skills/. Each skill is linked recursively, so the
          # directory and the skill folders stay real and writable (only the
          # files are store symlinks), and `claude plugin init` can still
          # scaffold into it. The attrset form lets skills come from flake
          # inputs; dropping a folder into claude/skills is still all a local
          # skill needs.
          skills = {
            # ASD-STE100 Simplified Technical English. Pinned in flake.lock;
            # `nix flake update simple-english` is the upgrade.
            simple-english = "${inputs.simple-english}/skills/simple-english";
          }
          // pstackSkills
          // flattenBuckets "${inputs.mattpocock-skills}/skills"
          // localSkills;

          # ~/.claude/agents/<name>.md, one link per file.
          agents = pstackAgents;
        };

        # The installer puts the launcher in ~/.local/bin. The Macs get that on
        # PATH from shell/env.nix, which the NixOS hosts do not import.
        home.sessionPath = lib.mkIf pkgs.stdenv.hostPlatform.isLinux [ "$HOME/.local/bin" ];

        home.activation = {
          claudeCodeNative = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            $DRY_RUN_CMD ${installNative}
          '';

          claudeCodeSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            $DRY_RUN_CMD ${mergeSettings}
          '';

          claudeCodeMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            $DRY_RUN_CMD ${mergeMcp}
          '';
        };
      };
    };
}
