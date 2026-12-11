{
  description = "logos-delivery nim build flake";

  nixConfig = {
    extra-substituters = [ "https://cache.nix.logos.co/public" ];
    extra-trusted-public-keys = [
      "public:zaDAOkd+E3cQyFm9J7qejQYd9HoLJc1SJvnk68hNWeI="
    ];
  };

  inputs = {
    # Pinning the commit to use same commit across different projects.
    # A commit from nixpkgs 25.11 release: https://github.com/NixOS/nixpkgs/tree/release-25.11
    # Includes the fetchCargoVendor crates.io CDN fix (nixpkgs 0fb82de3).
    nixpkgs.url = "github:NixOS/nixpkgs?rev=535f3e6942cb1cead3929c604320d3db54b542b9";

    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Zerokit v2.0.2 plus its MinGW rln package (vacp2p/zerokit#439's merge).
    # Keep rev in sync with the vendor/zerokit submodule.
    zerokit = {
      url = "github:vacp2p/zerokit/ea80f39be3e7944e4537b5f4726a7c4aabfe0ab5";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, rust-overlay, zerokit }:
    let
      systems = [
        "x86_64-linux" "aarch64-linux"
        "x86_64-darwin" "aarch64-darwin"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;

      lib = nixpkgs.lib;

      # Single source of truth for the semver: the `version` field of
      # logos_delivery.nimble. Kept in sync with git tags by the version-check CI.
      nimbleVersion =
        let line = lib.findFirst (l: lib.hasPrefix "version = " l)
                     "version = \"unknown\""
                     (lib.splitString "\n" (builtins.readFile ./logos_delivery.nimble));
        in lib.removeSuffix "\"" (lib.removePrefix "version = \"" line);

      # A flake sandbox has no .git, so `git describe` is impossible; the
      # commit comes from the flake metadata instead.
      shortRev = self.shortRev or self.dirtyShortRev or "dirty";

      nimbleOverlay = final: prev: {
        nimble = prev.nimble.overrideAttrs (_: {
          version = "0.26.0";
          src = prev.fetchFromGitHub {
            owner = "nim-lang";
            repo  = "nimble";
            rev   = "v0.26.0";
            fetchSubmodules = true;
            sha256 = "sha256-Jeo29dR/sTzdMzPrO1sGzo5zf0FMul5MhukW9xeKqEg=";
          };
        });
      };

      # The compiler version comes from the nim entry in nimble.lock, so Nix
      # and Nimble cannot drift. nixpkgs' nim-2_2 is older than the pin.
      nimVersion = (builtins.fromJSON (builtins.readFile ./nimble.lock)).packages.nim.version;

      nimOverlay = final: prev: {
        nim-unwrapped-2_2 = prev.nim-unwrapped-2_2.overrideAttrs (old: {
          version = nimVersion;
          # nixpkgs' own patches target 2.2.4 and no longer apply; these are
          # the nixpkgs-unstable versions, with openssl.patch rebased on 2.2.14.
          patches = [
            ./nix/patches/nim/NIM_CONFIG_DIR.patch
            ./nix/patches/nim/nixbuild.patch
            ./nix/patches/nim/extra-mangling.patch
            ./nix/patches/nim/openssl.patch
          ];
          src = prev.fetchurl {
            url = "https://nim-lang.org/download/nim-${nimVersion}.tar.xz";
            # Update together with the nim entry in nimble.lock.
            hash = "sha256-iSc/g/I3lGX0lMgnHv46Y82eeJITCLhHP0/+1TjbtTY=";
          };
        });
      };

      pkgsFor = system: import nixpkgs {
        inherit system;
        overlays = [ (import rust-overlay) nimbleOverlay nimOverlay ];
      };

      # One host platform's packages.
      packagesFor = { pkgs, zerokitRln, libpqPackage ? null }:
        let
          liblogosdelivery = pkgs.callPackage ./nix/default.nix {
            inherit pkgs;
            src = ./.;
            inherit zerokitRln libpqPackage;
            gitVersion = "v${nimbleVersion}-g${builtins.substring 0 6 shortRev}";
          };

          # `-d:postgres` binds libpq before main(), so each Windows artifact
          # receives the cross-built runtime through libpqPackage.
          wakucanary = pkgs.callPackage ./nix/default.nix {
            inherit pkgs;
            src = ./.;
            targets = ["wakucanary"];
            inherit zerokitRln libpqPackage;
          };

          logosdeliverynode = pkgs.callPackage ./nix/default.nix {
            inherit pkgs;
            src = ./.;
            targets = ["logosdeliverynode"];
            inherit zerokitRln libpqPackage;
            gitVersion = "v${nimbleVersion}-g${builtins.substring 0 6 shortRev}";
          };
        in {
          inherit liblogosdelivery wakucanary logosdeliverynode;
          # Expose librln so downstream consumers link the exact same build.
          rln = zerokitRln;
        };

      # The Windows build is a MinGW cross build, published the way zerokit
      # publishes its own (vacp2p/zerokit#438): packages.<build>.<name>-windows-x86_64.
      windowsPkgsFor = system: import nixpkgs {
        localSystem = system;
        crossSystem = {
          config = "x86_64-w64-mingw32";
          # msvcrt, matching MSYS2's MINGW64 environment -- so a DLL built
          # here and one built by the MSYS2 CI job share a C runtime.
          libc = "msvcrt";
        };
        # nimOverlay keeps the cross build on the locked Nim. nimbleOverlay is
        # deliberately absent: nimble is a devShell tool and a mingw-hosted
        # nimble neither builds nor is ever run.
        overlays = [ (import rust-overlay) nimOverlay ];
      };

      windowsPackagesFor = system:
        let
          pkgs = windowsPkgsFor system;
          libpq = import ./nix/libpq.nix { inherit pkgs; };
          windowsPackages = packagesFor {
            inherit pkgs;
            zerokitRln = import ./nix/zerokit.nix { inherit zerokit system; windows = true; };
            libpqPackage = libpq;
          } // { inherit libpq; };
        in
        lib.mapAttrs' (name: lib.nameValuePair "${name}-windows-x86_64") windowsPackages;
    in {
      packages = forAllSystems (system:
        let
          pkgs = pkgsFor system;
          nativePackages = packagesFor {
            inherit pkgs;
            zerokitRln = import ./nix/zerokit.nix { inherit zerokit system; };
          };
        in
        nativePackages // {
          default = nativePackages.liblogosdelivery;
        }
        # zerokit builds its MinGW rln only on x86_64-linux, so the Windows
        # packages live there too.
        // lib.optionalAttrs (system == "x86_64-linux") (windowsPackagesFor system)
      );

      devShells = forAllSystems (system:
        let
          pkgs = pkgsFor system;
        in {
          default = pkgs.mkShell {
            nativeBuildInputs = with pkgs; [
              nim-2_2
              nimble
            ];
          };
        }
      );
    };
}
