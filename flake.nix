{
  description = "Transparent email alias proxy: similar to SimpleLogin, built entirely on Cloudflare Workers";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    crane.url = "github:ipetkov/crane";
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, flake-utils, rust-overlay, crane, git-hooks }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        overlays = [ (import rust-overlay) ];
        pkgs = import nixpkgs { inherit system overlays; };
        rustToolchain = pkgs.rust-bin.stable.latest.minimal.override {
          extensions = [ "clippy" "rustfmt" ];
          targets = [ "wasm32-unknown-unknown" ];
        };
        craneLib = (crane.mkLib pkgs).overrideToolchain rustToolchain;

        src = pkgs.lib.cleanSourceWith {
          src = ./.;
          filter = path: type:
            (craneLib.filterCargoSources path type)
            || (builtins.match ".*assets/.*" path != null)
            # build.rs hashes the frontend stylesheets and public/boot.js.
            # public/app.js is gitignored (so Nix never copies it into the
            # flake store path) and Elm cannot compile offline inside a
            # derivation; the crane checks stub an empty public/app.js in
            # preBuild so build.rs succeeds without weakening its check
            # outside Nix.
            || (builtins.match ".*public/.*" path != null);
        };

        commonArgs = {
          inherit src;
          strictDeps = true;
        };

        cargoArtifacts = craneLib.buildDepsOnly commonArgs;

        crateCheckArgs = commonArgs // {
          inherit cargoArtifacts;
          preBuild = ''
            touch public/app.js
          '';
        };

        pre-commit-check = git-hooks.lib.${system}.run {
          src = ./.;
          hooks = {
            check-json.enable = true;
            check-merge-conflicts.enable = true;
            check-toml.enable = true;
            check-yaml.enable = true;
            detect-private-keys.enable = true;
            end-of-file-fixer.enable = true;
            mixed-line-endings.enable = true;
            trim-trailing-whitespace.enable = true;
            nixpkgs-fmt.enable = true;
            rustfmt = {
              enable = true;
              packageOverrides.cargo = rustToolchain;
              packageOverrides.rustfmt = rustToolchain;
            };
          };
        };
      in
      {
        checks = {
          inherit pre-commit-check;

          tests = craneLib.cargoTest crateCheckArgs;

          clippy = craneLib.cargoClippy (crateCheckArgs // {
            cargoClippyExtraArgs = "--all-targets -- -D warnings";
          });

          fmt = craneLib.cargoFmt {
            inherit src;
          };

          # elm-format is to Elm what rustfmt is to Rust: one canonical
          # layout, no configuration. It runs offline, so it can live here;
          # compiling the app cannot, because elm resolves its package
          # registry from the network. `elm make --optimize` runs in CI.
          elmFormat = pkgs.runCommand "elm-format-check"
            {
              nativeBuildInputs = [ pkgs.elmPackages.elm-format ];
            } ''
            elm-format --validate ${./frontend}/src
            touch $out
          '';
        };

        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            rustToolchain
            wrangler
            worker-build
            wasm-pack
            binaryen
            # Frontend. Same 0.19.2 the `elm` npm dependency pins, which is
            # what Cloudflare Workers Builds uses (no nix there). elm-format
            # backs the flake check above.
            elmPackages.elm
            elmPackages.elm-format
            # nodejs_22 ships npm, which `npm ci` needs locally.
            nodejs_22
          ];
          shellHook = ''
            ${pre-commit-check.shellHook}
            # Share build artifacts across git worktrees of this crate instead
            # of accumulating a multi-GB ./target per worktree. CI caches
            # ./target explicitly, so leave CARGO_TARGET_DIR unset when CI is set.
            if [ -z "''${CI:-}" ]; then
              export CARGO_TARGET_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/cargo-target/cutout"
            fi
            echo "Cutout dev environment"
            echo "  npm run build:frontend - Compile the Elm app to public/app.js"
            echo "  wrangler dev           - Start local dev server"
            echo "  wrangler deploy        - Deploy to Cloudflare"
            echo "  nix flake check        - Run CI checks"
          '';
        };
      }
    );
}
