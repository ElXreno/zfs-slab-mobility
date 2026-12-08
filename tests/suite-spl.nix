{
  mkCompare,
  mkSplReap,
  collect,
  runsFor,
  runsForSeeds,
}:

let
  splReapRuns = {
    stock = mkSplReap {
      variant = "stock";
      expectDrained = false;
    };
    splReap = mkSplReap {
      variant = "splReap";
      expectDrained = true;
    };
    arclru = mkSplReap {
      variant = "arclru";
      expectDrained = true;
    };
  };
in
{
  separation = mkCompare {
    name = "separation";
    order = [
      "stock"
      "separation"
    ];
    runs = {
      stock = runsFor { } "stock";
      separation = runsFor { } "separation";
    };
    expect = [
      {
        metric = "slab_in";
        from = "stock";
        to = "separation";
        atMost = 0.3;
      }
      {
        metric = "pinned";
        from = "stock";
        to = "separation";
        atMost = 0.6;
      }
    ];
  };

  kvmem = mkCompare {
    name = "kvmem";
    phase = "reread";
    order = [
      "separation"
      "nokswapd"
    ];
    runs =
      let
        bigRecords = {
          recordSize = "1m";
          compression = "zstd-3";
          fileSize = 1048576;
          files = 6000;
          cores = 4;
          readJobs = 32;
          burstJobs = 512;
        };
      in
      {
        separation = runsForSeeds [ 1 2 3 4 5 ] bigRecords "separation";
        nokswapd = runsForSeeds [ 1 2 3 4 5 ] bigRecords "nokswapd";
      };
    expect = [
      {
        metric = "kswapd_scan";
        from = "separation";
        to = "nokswapd";
        atMost = 0.5;
        floor = 250;
        skipNoSignal = true;
      }
      {
        metric = "arc_size";
        from = "separation";
        to = "nokswapd";
        atLeast = 1.05;
        gate = "kswapd_scan";
        floor = 250;
        skipNoSignal = true;
      }
    ];
  };

  spl-reap = collect "spl-reap" splReapRuns ''
    ["run", "expect_drained", "slab_warm_mib", "obj_warm_mib", "slab_after_mib", "obj_after_mib"],
    (.[] | [.name, .expect_drained, (.slab_warm / 1048576 | floor), (.obj_warm / 1048576 | floor),
      (.slab_after / 1048576 | floor), (.obj_after / 1048576 | floor)]) | @tsv'';
}
