{
  description = "Patches and VM tests for smoother OpenZFS behaviour under Linux memory management";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    {
      patches = import ./nix/patches.nix;
    }
    //
      # Linux only by nature: the tool reads /proc/kpageflags and the tests build
      # kernels.
      flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            # nixpkgs marks a ZFS release broken past the newest kernel it was
            # tested against. The point of this repository is the pair that sits
            # just past that line, and it builds and runs.
            config.problems.handlers.zfs.broken = "ignore";
          };
          inherit (pkgs) lib;

          fragview = pkgs.callPackage ./packages/fragview/package.nix { };
          fragload = pkgs.callPackage ./packages/fragload/package.nix { };
          fragcheck = pkgs.callPackage ./packages/fragcheck/package.nix { };
          fragspike = pkgs.callPackage ./packages/fragspike/package.nix { };
          mmapcheck = pkgs.callPackage ./packages/mmapcheck/package.nix { };

          suite = import ./tests {
            inherit
              pkgs
              lib
              fragview
              fragload
              fragcheck
              fragspike
              mmapcheck
              ;
          };
        in
        {
          checks = lib.optionalAttrs (system == "x86_64-linux") suite.checks;
          ciChecks = lib.optionalAttrs (system == "x86_64-linux") (
            lib.getAttrs [
              "lru-health"
              "spl-reap"
              "arc-lru"
              "arc-lru-lts"
              "arc-lru-memcg"
              "arc-lru-l2arc"
              "arc-lru-raidz"
              "arc-lru-crypt"
              "arc-lru-deadlock"
              "bclone-eio"
              "zpl-readahead-deadlock"
              "zpl-readahead-bytes"
              "zpl-readahead-subpage"
              "zpl-readahead-zeropage"
            ] suite.checks
          );
          legacyPackages = lib.optionalAttrs (system == "x86_64-linux") {
            inherit (suite) variants;
          };

          packages = {
            inherit
              fragview
              fragload
              fragcheck
              fragspike
              mmapcheck
              ;
            default = fragview;
          }
          // lib.optionalAttrs (system == "x86_64-linux") {
            # Against the stock kernel, so the module compiles without waiting on
            # a kernel build. The variants carry their own build of it.
            slabwho = pkgs.linuxPackages_latest.callPackage ./packages/slabwho/package.nix { };
          };

          devShells.default = pkgs.mkShell {
            packages = [
              pkgs.go
              pkgs.gopls
              pkgs.jq
              pkgs.nixfmt
            ];
          };

        }
      );
}
