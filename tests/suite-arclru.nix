{
  pkgs,
  lib,
  mkRun,
  mkCompare,
  mkMemcg,
  mkEvictStall,
  mkLruHealth,
  collect,
  seeds,
  runsFor,
  runsForSeeds,
}:

let
  spikeScene = {
    seed = 1;
    cores = 12;
    memoryMB = 8192;
    files = 16384;
    encrypted = true;
    thp = "madvise";
    preempt = "full";
    spikeMB = 6963;
    spikeSwapMB = 1024;
    spikeDirect = true;
    spikeWriters = true;
    spikePin = true;
    spikeExpectShrink = true;
    spikeToleratesStall = true;
    spikeJobs = 24;
    spikeArcMaxMB = 512;
    spikeReaderJobs = 4;
    spikeRounds = 5;
    hungTaskSeconds = 20;
  };

  mkArcLruGate =
    name: variant:
    let
      hogged = {
        seed = 1;
        cores = 2;
        anonHogMB = 3072;
      };
      folio = mkRun (
        hogged
        // {
          inherit variant;
          compactWhileWarm = true;
          expectSwap = false;
          verifyAfter = true;
        }
      );
      stock = mkRun (
        hogged
        // {
          variant = if variant == "arclruLts" then "stockLts" else "stock";
        }
      );
    in
    pkgs.runCommand name
      {
        nativeBuildInputs = [ pkgs.jq ];
        inherit folio stock;
      }
      ''
        mkdir -p $out
        ln -s $folio $out/${variant}
        ln -s $stock $out/stock
        swapped=$(jq '.zswpout + .pswpout' $stock/hog.json)
        kept=$(jq '.zswpout + .pswpout' $folio/hog.json)
        stock_arc=$(jq '.arc_size_after' $stock/hog.json)
        folio_arc=$(jq '.arc_size_after' $folio/hog.json)
        stock_avail=$(jq '.mem_available - .mem_free' $stock/hog.json)
        folio_avail=$(jq '.mem_available - .mem_free' $folio/hog.json)
        echo "stock: swap=$swapped arc_after=$stock_arc avail_delta=$stock_avail | ${variant}: swap=$kept arc_after=$folio_arc avail_delta=$folio_avail" | tee $out/summary
        test "$kept" -eq 0
        test "$swapped" -gt 0 -o $((stock_arc * 2)) -lt "$folio_arc"
        test "$folio_avail" -gt $((stock_avail * 4))
      '';

  memcgRuns =
    variant:
    pkgs.runCommand "memcg-lru-${variant}"
      {
        runs = map (seed: mkMemcg { inherit variant seed; }) seeds;
      }
      ''
        mkdir -p $out
        for r in $runs; do
          ln -s $r $out/$(basename $r)
        done
      '';

  evictStallRuns = {
    arclru = mkEvictStall { variant = "arclru"; };
    arclru-sub4 = mkEvictStall {
      variant = "arclru";
      sublists = 4;
    };
    arclru-rs1m = mkEvictStall {
      variant = "arclru";
      bigRecord = "1M";
    };
    arclruCompaction = mkEvictStall { variant = "arclruCompaction"; };
    stock = mkEvictStall { variant = "stock"; };
  };
in
{
  arc-lru = mkArcLruGate "arc-lru" "arclru";
  arc-lru-compaction = mkArcLruGate "arc-lru-compaction" "arclruCompaction";
  arc-lru-lts = mkArcLruGate "arc-lru-lts" "arclruLts";

  lru-health = mkLruHealth { variant = "arclru"; };
  lru-health-compaction = mkLruHealth { variant = "arclruCompaction"; };

  arc-lru-kasan = mkRun {
    variant = "kasan";
    seed = 1;
    cores = 4;
    memoryMB = 12288;
    anonHogMB = 6144;
    compactWhileWarm = true;
    verifyAfter = true;
  };

  arc-lru-l2arc = mkRun {
    variant = "arclru";
    seed = 2;
    cores = 2;
    l2arc = true;
    anonHogMB = 3072;
    expectSwap = false;
    verifyAfter = true;
  };

  arc-lru-crypt = mkRun {
    variant = "arclru";
    seed = 1;
    cores = 4;
    encrypted = true;
    compactWhileWarm = true;
    compactRounds = 30;
    compactSeconds = 300;
    readerJobs = 4;
    hogWhileCompacting = 2048;
    arcPinMB = 3072;
    anonHogMB = 3072;
    expectSwap = false;
    hungTaskSeconds = 20;
    verifyAfter = true;
  };

  arc-lru-raidz = mkRun {
    variant = "arclru";
    seed = 3;
    cores = 2;
    raidz = true;
    anonHogMB = 3072;
    expectSwap = false;
    verifyAfter = true;
  };

  arc-lru-deadlock = mkRun {
    variant = "inject";
    seed = 1;
    cores = 2;
    encrypted = true;
    holdOtherInject = true;
    arcFloorPinned = true;
    anonHogMB = 3072;
    expectSwap = false;
    hungTaskSeconds = 20;
  };

  arc-lru-reclaim-spike = mkRun (spikeScene // { variant = "arclru"; });
  reclaim-spike-stock = mkRun (spikeScene // { variant = "stock"; });
  arc-lru-reclaim-spike-kasan = mkRun (
    spikeScene
    // {
      variant = "kasan";
      memoryMB = 11264;
      spikeOldFiles = 7;
      spikeRounds = 1;
      spikeSeconds = 900;
    }
  );

  arc-lru-memcg = memcgRuns "arclru";
  memcg-stock = memcgRuns "stock";

  arc-lru-soak = mkRun {
    variant = "arclru";
    seed = 4;
    cores = 4;
    soakSeconds = 6 * 3600;
    verifyAfter = true;
  };

  evict-stall = collect "evict-stall" evictStallRuns ''
    ["run", "verdict", "expect_stall", "phase", "seconds", "stuck_tasks", "folio_splits", "prelock_busy", "evict_held"],
    (.[] | [.name, .verdict, .expect_stall, .phase, .seconds, .stuck_tasks, (.delta.folio_split_calls // 0),
      (.delta.abd_lru_prelock_busy // 0), (.delta.lru_evict_held // 0)]) | @tsv'';

  bclone-eio = mkRun {
    variant = "arclru";
    seed = 2;
    cloneWhileWarm = true;
    fileSize = 4 * 1024 * 1024;
    files = 512;
    cores = 4;
    readJobs = 8;
    cloneJobs = 8;
    cloneSeconds = 120;
    compactRounds = 12;
    encrypted = true;
    dedupDest = true;
    snapshotWhileCloning = true;
    writeWhileCloning = true;
  };

  bclone-stock = mkRun {
    variant = "stock";
    seed = 1;
    cloneWhileWarm = true;
    fileSize = 4 * 1024 * 1024;
    files = 512;
    cores = 4;
    readJobs = 8;
    cloneJobs = 8;
    cloneSeconds = 300;
    encrypted = true;
    dedupDest = true;
    snapshotWhileCloning = true;
    writeWhileCloning = true;
  };

  bclone-nowait = mkRun {
    variant = "arclru";
    seed = 3;
    cloneWhileWarm = true;
    fileSize = 4 * 1024 * 1024;
    files = 512;
    cores = 4;
    readJobs = 8;
    cloneJobs = 8;
    cloneSeconds = 300;
    encrypted = true;
    dedupDest = true;
    snapshotWhileCloning = true;
    writeWhileCloning = true;
    bcloneWaitDirty = 0;
  };

  bclone-kasan = mkRun {
    variant = "kasan";
    seed = 1;
    cloneWhileWarm = true;
    fileSize = 4 * 1024 * 1024;
    files = 256;
    cores = 4;
    readJobs = 4;
    cloneJobs = 4;
    cloneSeconds = 300;
    compactRounds = 30;
    memoryMB = 12288;
    encrypted = true;
    dedupDest = true;
    snapshotWhileCloning = true;
    writeWhileCloning = true;
  };

  mobility = mkCompare {
    name = "mobility";
    order = [
      "separation"
      "arclru"
    ];
    runs = {
      separation = runsFor { } "separation";
      arclru = runsFor { } "arclru";
    };
    expect = [
      {
        metric = "blocks_movable";
        from = "separation";
        to = "arclru";
        atLeast = 1.5;
      }
      {
        metric = "pinned";
        from = "separation";
        to = "arclru";
        atMost = 1.5;
      }
    ];
  };

  highorder = mkCompare {
    name = "highorder";
    phase = "frozen";
    order = [
      "separation"
      "arclru"
      "arclruCompaction"
    ];
    runs =
      let
        threeSeeds = runsForSeeds seeds { hugeDemand = 1024; };
      in
      {
        separation = threeSeeds "separation";
        arclru = threeSeeds "arclru";
        arclruCompaction = threeSeeds "arclruCompaction";
      };
  };
}
