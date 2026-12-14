{
  description = "OpenCode (Rune) desktop";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    crane.url = "github:ipetkov/crane";
  };

  # Prebuilt outputs (pushed with `cachix push crayonnova`). Only honoured for trusted users;
  # otherwise add the same two settings to the system Nix config.
  nixConfig = {
    extra-substituters = [ "https://crayonnova.cachix.org" ];
    extra-trusted-public-keys = [ "crayonnova.cachix.org-1:UwQPn5wkMRgL8MQiusH8z9sFyI9SdeA9qQNEygXSUeY=" ];
  };

  outputs = { self, nixpkgs, crane }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in {
      packages = forAll (pkgs:
        let
          inherit (pkgs) lib;

          # crates/terminal/build_support.rs pins these; keep in sync when Ghostty is bumped.
          ghosttySrc = pkgs.fetchurl {
            url = "https://tip.files.ghostty.org/83fb95624b0439ee660c2679b43b38c8b63769cd/libghostty-vt-source.tar.gz";
            sha256 = "ed57ae9b95581c88f2614e976c1d3f146c02d443a3c26139200eb9de6e645eb4";
          };

          # Zig's package downloads, done once with network access (fixed-output derivation).
          ghosttyZigDeps = pkgs.stdenvNoCC.mkDerivation {
            name = "ghostty-vt-zig-deps";
            src = ghosttySrc;
            nativeBuildInputs = [ pkgs.zig pkgs.cacert pkgs.git ];
            dontConfigure = true;
            dontBuild = true;
            dontFixup = true;
            installPhase = ''
              export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig HOME=$TMPDIR
              # Same GitHub mirror for arocc that crates/terminal/build.rs uses (Codeberg is flaky).
              (cd $TMPDIR && zig fetch git+https://github.com/Vexu/arocc#d0c8c4d9c55daa7ef6e40cf0f630a5b5e900989b)
              zig build --fetch=all
              mv $ZIG_GLOBAL_CACHE_DIR/p $out
            '';
            outputHashMode = "recursive";
            outputHashAlgo = "sha256";
            outputHash = "sha256-82Ife6Av0wfZLmovdEdJFgsG5MI4swCeOB3dbvgBDSU=";
          };

          # Flags mirror build_from_source in crates/terminal/build.rs.
          ghosttyVt = pkgs.stdenv.mkDerivation {
            name = "libghostty-vt";
            src = ghosttySrc;
            nativeBuildInputs = [ pkgs.zig ];
            dontConfigure = true;
            dontFixup = true;
            buildPhase = ''
              export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig HOME=$TMPDIR
              # Zig 0.17 caches packages as p/<hash>.tar.gz, which --system does not read; seed the cache instead.
              mkdir -p $ZIG_GLOBAL_CACHE_DIR/p && cp ${ghosttyZigDeps}/* $ZIG_GLOBAL_CACHE_DIR/p/
              zig build \
                -Demit-lib-vt=true -Doptimize=ReleaseFast -Dsimd=true -Dcpu=baseline \
                -Dversion-string=1.4.0-main+83fb956 -Dapp-runtime=none \
                -Demit-xcframework=false -Demit-themes=false \
                --prefix $out
            '';
            installPhase = "true";
          };

          # Loaded with dlopen at runtime (wgpu, winit, fontconfig).
          runtimeLibs = with pkgs; [
            vulkan-loader libGL wayland libxkbcommon fontconfig
            libx11 libxcursor libxi libxrandr libxcb
          ];

          craneLib = crane.mkLib pkgs;

          # Shared by the dependency build and the app build: any difference changes the deps hash.
          commonArgs = {
            pname = "opencode-desktop";
            version = "0.0.1";
            src = self;
            strictDeps = true;
            CARGO_PROFILE = "release-quick"; # what Linux CI ships; `release` is fat LTO (~10 GB RAM, up to an hour)
            cargoExtraArgs = "--locked -p opencode-desktop";
            doCheck = false; # repo has no tests

            nativeBuildInputs = with pkgs; [ pkg-config cmake nasm clang rustPlatform.bindgenHook makeWrapper ];
            buildInputs = with pkgs; [ fontconfig libxkbcommon wayland libx11 libxcb dbus udev openssl alsa-lib zstd sqlite ];

            GHOSTTY_VT_LIB = "${ghosttyVt}/lib/libghostty-vt.a";

            # The linker wrapper .cargo/config.toml names starts `#!/usr/bin/env bash`; no /usr/bin/env in the sandbox.
            postPatch = "patchShebangs --build apps/desktop/scripts/link-order-linux.sh";

            # rune-paint's build.rs reads ../rune-render/src/shaders (git layout); vendored crates sit apart,
            # so stage them at rune-paint/shaders/ the way rune's publish-crates.sh does.
            cargoVendorDir = craneLib.vendorCargoDeps {
              src = self;
              # psychoscript commits a `Cargo.toml.orig`, a name `cargo package` (used by crane to list
              # a crate's files) rejects; it's only a leftover, so drop it.
              overrideVendorGitCheckout = ps: drv: drv.overrideAttrs (old: {
                preInstall = (old.preInstall or "") + ''
                  find . -name Cargo.toml.orig -delete
                '' + lib.optionalString (lib.any (p: lib.hasPrefix "git+https://github.com/anomalyco/rune" p.source) ps) ''
                  cp -r crates/rune-render/src/shaders crates/rune-paint/shaders
                '';
              });
            };
          };

          # Every third-party crate. Its hash depends only on Cargo.toml/Cargo.lock, so this is the part
          # worth caching: an app code edit rebuilds only the workspace crates on top.
          cargoArtifacts = craneLib.buildDepsOnly (commonArgs // {
            # crane's dummy source stubs out every local crate. Put back what deps really need:
            # vendor/libmimalloc-sys (a third-party [patch]), and the linker wrapper .cargo/config.toml
            # names (it only reorders the final binary, else `exec cc`).
            dummySrc = craneLib.mkDummySrc {
              src = self;
              extraDummyScript = ''
                rm -rf $out/vendor && cp -r ${./vendor} $out/vendor
                install -Dm755 ${./apps/desktop/scripts/link-order-linux.sh} $out/apps/desktop/scripts/link-order-linux.sh
              '';
            };
          });
        in {
          deps = cargoArtifacts;

          default = craneLib.buildPackage (commonArgs // {
            inherit cargoArtifacts;
            OPENCODE_RUNE_COMMIT = self.rev or "dirty"; # not in commonArgs: it changes every commit

            postFixup = ''
              wrapProgram $out/bin/opencode-desktop \
                --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
            '';

            meta.mainProgram = "opencode-desktop";
          });
        });

      apps = forAll (pkgs: {
        default = { type = "app"; program = nixpkgs.lib.getExe self.packages.${pkgs.system}.default; };
      });
    };
}
