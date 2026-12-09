{
  mkCompare,
  mkSplReap,
  collect,
  runsFor,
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

  spl-reap = collect "spl-reap" splReapRuns ''
    ["run", "expect_drained", "slab_warm_mib", "obj_warm_mib", "slab_after_mib", "obj_after_mib"],
    (.[] | [.name, .expect_drained, (.slab_warm / 1048576 | floor), (.obj_warm / 1048576 | floor),
      (.slab_after / 1048576 | floor), (.obj_after / 1048576 | floor)]) | @tsv'';
}
