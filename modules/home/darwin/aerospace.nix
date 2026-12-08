# AeroSpace config. aerospace.toml is rendered from aerospace/aerospace.toml.in,
# substituting the gaps from flake.lib.barGeometry (bar-geometry.nix) and the
# per-host window rules, so edits need `darwin-rebuild switch` (which also
# reloads AeroSpace; see reloadAerospace below).
#
# ~/.config/aerospace is managed as a whole directory (one linkFarm symlink),
# not as a file nested under it. A nested file under a path home-manager
# previously linked as a directory gets written through the stale link
# instead; that once leaked the rendered toml back into this repo.
#
# Pair with `flake.modules.darwin.window-manager-aerospace`, which installs
# the package and launchd agent.
{ config, ... }:
let
  geom = config.flake.lib.barGeometry;
in
{
  flake.modules.homeManager.darwin-aerospace =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      # A list, not an attrset: order decides which rule wins, and attrset keys
      # would sort 'com.google.Chrome' above 'com.google.Chrome.app.<id>' — so a
      # Chrome PWA would land wherever plain Chrome goes.
      #
      # Values go in TOML literal strings ('…'), so a title regex's
      # backslashes reach AeroSpace unescaped.
      windowRules = lib.concatMapStrings (
        rule:
        lib.concatLines (
          [
            ""
            "[[on-window-detected]]"
            "if.app-id = '${rule.appId}'"
          ]
          ++ lib.optional (
            rule.windowTitleRegex != null
          ) "if.window-title-regex-substring = '${rule.windowTitleRegex}'"
          ++ [ "run = 'move-node-to-workspace ${rule.workspace}'" ]
        )
      ) config.local.aerospace.windowAssignments;

      aerospaceToml = pkgs.replaceVars ./aerospace/aerospace.toml.in {
        outerTop = toString geom.outerTop;
        innerGap = toString geom.innerGap;
        outerGap = toString geom.outerGap;
        inherit windowRules;
        firstMonitor = config.local.aerospace.workspaceMonitors.first;
        secondMonitor = config.local.aerospace.workspaceMonitors.second;
      };
    in
    {
      options.local.aerospace.windowAssignments = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              appId = lib.mkOption {
                type = lib.types.str;
                example = "net.kovidgoyal.kitty";
                description = "CFBundleIdentifier, as reported by `aerospace list-windows --all --json --format '%{app-bundle-id}%{app-name}%{workspace}'`.";
              };
              workspace = lib.mkOption {
                type = lib.types.str;
                example = "1";
                description = "Workspace this app's windows move to when detected.";
              };
              windowTitleRegex = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "\\(m2north\\.com\\)$";
                description = ''
                  Also require the window title to contain a match for this
                  regex. Chrome appends the profile to every window title,
                  e.g. `– Brett (m2north.com)`, so this can split Chrome by
                  profile. Put a title rule above the same app's
                  catch-all: only the first matching rule runs.
                '';
              };
            };
          }
        );
        default = [ ];
        description = ''
          Apps this machine pins to a workspace, rendered into aerospace.toml as
          `[[on-window-detected]]` blocks. `appId` must match the bundle ID
          exactly; if two rules match, only the first runs.

          Rules fire on window detection, so they do not move windows that are
          already open. Apply them to the current session with
          `aerospace run-callback --for-every-window on-window-detected`.
        '';
      };

      options.local.aerospace.workspaceMonitors = {
        first = lib.mkOption {
          type = lib.types.str;
          default = "main";
          example = "odyssey";
          description = "AeroSpace monitor pattern for workspaces 1–5.";
        };
        second = lib.mkOption {
          type = lib.types.str;
          default = "secondary";
          example = "built-in";
          description = "AeroSpace monitor pattern for workspaces 6–0.";
        };
      };

      config.xdg.configFile."aerospace".source = pkgs.linkFarm "aerospace-config" [
        {
          name = "aerospace.toml";
          path = aerospaceToml;
        }
      ];

      # Reload on every switch, after writeBoundary so the new toml is
      # linked. `|| true` keeps the switch from failing when the daemon isn't
      # running yet (first install).
      config.home.activation.reloadAerospace = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run ${pkgs.aerospace}/bin/aerospace reload-config || true
      '';
    };
}
