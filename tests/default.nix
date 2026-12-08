{
  pkgs,
  lib,
  fragview,
  fragload,
  fragcheck,
  fragspike,
  mmapcheck,
}:

let
  variants = import ../nix/variants.nix { inherit pkgs lib; };

  mkRun = import ./run.nix {
    inherit
      pkgs
      lib
      variants
      fragload
      fragcheck
      fragspike
      ;
  };

  mkCompare = import ./compare.nix { inherit pkgs lib fragview; };

  mkMemcg = import ./memcg-lru.nix {
    inherit
      pkgs
      lib
      variants
      fragcheck
      ;
  };

  mkMmapSparse = import ./mmap-sparse.nix { inherit pkgs lib variants; };
  mkCompactionIsolate = import ./compaction-isolate.nix { inherit pkgs lib variants; };
  mkZplReadahead = import ./zpl-readahead.nix {
    inherit
      pkgs
      lib
      variants
      mmapcheck
      ;
  };
  mkEvictStall = import ./evict-stall.nix {
    inherit
      pkgs
      lib
      variants
      fragload
      fragcheck
      ;
  };
  mkLruHealth = import ./lru-health.nix {
    inherit
      pkgs
      lib
      variants
      fragload
      fragcheck
      ;
  };
  mkSplReap = import ./spl-reap.nix { inherit pkgs lib variants; };
  mkExecStart = import ./exec-start.nix { inherit pkgs variants; };

  collect =
    name: runs: columns:
    pkgs.runCommand name
      {
        nativeBuildInputs = [ pkgs.jq ];
        passthru = runs;
      }
      ''
        mkdir -p $out
        ${lib.concatStrings (lib.mapAttrsToList (n: r: "ln -s ${r} $out/${n}\n") runs)}
        jq -r -s '${columns}' $out/*/result.json | tee $out/report.tsv
      '';

  seeds = [
    1
    2
    3
  ];

  runsForSeeds =
    theseSeeds: args: variant:
    map (seed: mkRun (args // { inherit variant seed; })) theseSeeds;
  runsFor = runsForSeeds seeds;

  checks =
    (import ./suite-arclru.nix {
      inherit
        pkgs
        lib
        mkRun
        mkCompare
        mkMemcg
        mkEvictStall
        mkLruHealth
        collect
        seeds
        runsFor
        runsForSeeds
        ;
    })
    // (import ./suite-spl.nix {
      inherit
        mkCompare
        mkSplReap
        collect
        runsFor
        runsForSeeds
        ;
    })
    // (import ./suite-readahead.nix {
      inherit
        pkgs
        lib
        mkZplReadahead
        mkMmapSparse
        mkExecStart
        collect
        seeds
        ;
    })
    // (import ./suite-compaction.nix {
      inherit
        pkgs
        lib
        mkCompactionIsolate
        seeds
        ;
    });
in
{
  inherit checks variants;
}
