{
  pkgs,
  lib,
  mkCompactionIsolate,
  seeds,
}:

let
  compactionIsolateRuns = lib.listToAttrs (
    lib.concatMap
      (
        variant:
        map (seed: {
          name = "${variant}-seed${toString seed}";
          value = mkCompactionIsolate { inherit variant seed; };
        }) seeds
      )
      [
        "stock"
        "arclruCompaction"
      ]
  );
in
{
  compaction-isolate =
    pkgs.runCommand "compaction-isolate"
      {
        nativeBuildInputs = [ pkgs.jq ];
        passthru = compactionIsolateRuns;
      }
      ''
        mkdir -p $out
        ${lib.concatStrings (lib.mapAttrsToList (n: r: "ln -s ${r} $out/${n}\n") compactionIsolateRuns)}
        jq -r -s '
          ["run", "free_unused", "free_taken", "pgmigrate_success", "dip_mib", "free_before_mib",
           "compaction_s", "pgmigrate_fail", "mthp_split"],
          (.[] | [.name, .free_unused, .free_taken, .pgmigrate_success, .dip_mib, .free_before_mib,
            .compaction_s, .pgmigrate_fail, .mthp_split])
          | @tsv' $out/*/result.json | tee $out/report.tsv
      '';
}
