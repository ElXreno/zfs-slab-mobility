{
  pkgs,
  lib,
  mkZplReadahead,
  mkMmapSparse,
  mkExecStart,
  collect,
  seeds,
}:

let
  dense = {
    sparseGB = 4;
    strideMB = 64;
    chunkMB = 64;
  };

  mmapSparseRuns = {
    xfs-stock = mkMmapSparse {
      variant = "stock";
      fs = "xfs";
    };
    zfs-stock = mkMmapSparse { variant = "stock"; };
    zfs-arclru = mkMmapSparse { variant = "arclru"; };
    zfs-arclru-nommap = mkMmapSparse {
      variant = "arclru";
      mmap = false;
    };
    zfs-arclru-nomglru = mkMmapSparse {
      variant = "arclru";
      mglru = false;
    };
    zfs-arclru-ra128 = mkMmapSparse {
      variant = "arclru";
      readAheadKB = 128;
    };
    zfs-arclru-ra1024 = mkMmapSparse {
      variant = "arclru";
      readAheadKB = 1024;
    };
    zfs-stock-ra1024 = mkMmapSparse {
      variant = "stock";
      readAheadKB = 1024;
    };
    zfs-stockRa-ra1024 = mkMmapSparse {
      variant = "stockRa";
      readAheadKB = 1024;
    };
    zfs-stockRa-ra128 = mkMmapSparse {
      variant = "stockRa";
      readAheadKB = 128;
    };
    xfs-stock-dense = mkMmapSparse (
      dense
      // {
        variant = "stock";
        fs = "xfs";
      }
    );
    zfs-stock-dense = mkMmapSparse (dense // { variant = "stock"; });
    zfs-stock-dense-ra1024 = mkMmapSparse (
      dense
      // {
        variant = "stock";
        readAheadKB = 1024;
      }
    );
    zfs-stockRa-dense-ra1024 = mkMmapSparse (
      dense
      // {
        variant = "stockRa";
        readAheadKB = 1024;
      }
    );
  };

  zplDeadlockRuns =
    lib.listToAttrs (
      lib.concatMap
        (
          variant:
          map (seed: {
            name = "${variant}-seed${toString seed}";
            value = mkZplReadahead {
              inherit variant seed;
              scene = "deadlock";
              expectStall = variant == "stock";
            };
          }) seeds
        )
        [
          "stock"
          "stockRa"
        ]
    )
    // {
      arclru-seed1 = mkZplReadahead {
        variant = "arclru";
        scene = "deadlock";
      };
    };

  zplBytesRuns = {
    stock-ra1024 = mkZplReadahead {
      variant = "stock";
      scene = "bytes";
      readAheadKB = 1024;
    };
    stockRa-ra1024 = mkZplReadahead {
      variant = "stockRa";
      scene = "bytes";
      readAheadKB = 1024;
    };
    stockRa-ra128 = mkZplReadahead {
      variant = "stockRa";
      scene = "bytes";
      readAheadKB = 128;
    };
    arclru-ra1024 = mkZplReadahead {
      variant = "arclru";
      scene = "bytes";
      readAheadKB = 1024;
    };
  };

  zplSubpageRuns =
    lib.genAttrs
      [
        "stockLtsRaNoGuard"
        "stockLtsRa"
        "stockRaNoGuard"
        "stockRa"
        "arclru"
      ]
      (
        variant:
        mkZplReadahead {
          inherit variant;
          scene = "subpage";
          expectWrong = variant == "stockLtsRaNoGuard";
        }
      );

  zplZeroPageRuns = lib.listToAttrs (
    lib.concatMap
      (variant: [
        {
          name = variant;
          value = mkZplReadahead {
            inherit variant;
            scene = "zeropage";
          };
        }
        {
          name = "${variant}-inject";
          value = mkZplReadahead {
            inherit variant;
            scene = "zeropage";
            inject = true;
          };
        }
      ])
      [
        "stockLts"
        "stockLtsRa"
        "stockRa"
      ]
  );

  execStartRuns = lib.listToAttrs (
    map
      (
        {
          variant,
          ra,
          seed ? 1,
        }:
        {
          name =
            "${variant}-ra${if ra == null then "default" else toString ra}"
            + lib.optionalString (seed != 1) "-seed${toString seed}";
          value = mkExecStart {
            inherit variant seed;
            readAheadKB = ra;
          };
        }
      )
      (
        lib.concatMap
          (
            seed:
            map (r: r // { inherit seed; }) [
              {
                variant = "stock";
                ra = null;
              }
              {
                variant = "stockRa";
                ra = null;
              }
              {
                variant = "stock";
                ra = 128;
              }
            ]
          )
          [
            2
            3
          ]
        ++ [
          {
            variant = "stock";
            ra = null;
          }
          {
            variant = "stockRa";
            ra = null;
          }
          {
            variant = "stock";
            ra = 0;
          }
          {
            variant = "stock";
            ra = 128;
          }
          {
            variant = "stockRa";
            ra = 0;
          }
          {
            variant = "stockRa";
            ra = 128;
          }
          {
            variant = "stockRa";
            ra = 1024;
          }
        ]
      )
  );
in
{
  zpl-readahead-deadlock = collect "zpl-readahead-deadlock" zplDeadlockRuns ''
    ["run", "verdict", "blocked_tasks", "expect_stall", "last_progress"],
    (.[] | [.name, .verdict, .blocked_tasks, .expect_stall, .last_progress]) | @tsv'';

  zpl-readahead-subpage = collect "zpl-readahead-subpage" zplSubpageRuns ''
    ["run", "rounds", "held", "wrong", "expect_wrong"],
    (.[] | [.name, .rounds, .held, .wrong, .expect_wrong]) | @tsv'';

  zpl-readahead-zeropage = collect "zpl-readahead-zeropage" zplZeroPageRuns ''
    ["run", "rounds", "held", "wrong", "expect_wrong"],
    (.[] | [.name, .rounds, .held, .wrong, .expect_wrong]) | @tsv'';

  zpl-readahead-bytes = collect "zpl-readahead-bytes" zplBytesRuns ''
    ["run", "files", "wrong", "big_pages", "big_majflt"],
    (.[] | [.name, .files, (.wrong | length), .big_pages, (.big_majflt | tostring)]) | @tsv'';

  exec-start = collect "exec-start" execStartRuns ''
    ["run", "read_ahead_kb", "median_wall_s", "median_disk_mib", "median_majflt", "walls"],
    (.[] | [.name, .read_ahead_kb, .median_wall, (.median_disk_mib | floor), .median_majflt, (.walls | tostring)]) | @tsv'';

  mmap-sparse =
    pkgs.runCommand "mmap-sparse"
      {
        nativeBuildInputs = [ pkgs.jq ];
        passthru = mmapSparseRuns;
      }
      ''
        mkdir -p $out
        ${lib.concatStrings (lib.mapAttrsToList (n: r: "ln -s ${r} $out/${n}\n") mmapSparseRuns)}
        jq -r -s '
          ["run", "cold_swap_MiB", "permille", "warm_reread_MiB", "arc_min_MiB", "mapped_peak_MiB",
           "wall_s", "sys_s", "majfault", "steal_anon", "steal_file", "psi_full_ms"],
          (.[] | [.name, (.cold_swap_peak / 1048576 | floor), .cold_swapped_permille,
            (.warm_reread_disk / 1048576 | floor), (.arc_min / 1048576 | floor),
            (.mapped_peak / 1048576 | floor), .stream_wall_s, .stream_sys_s, .pgmajfault,
            .pgsteal_anon, .pgsteal_file, .psi_full_ms])
          | @tsv' $out/*/result.json | tee $out/report.tsv
      '';
}
