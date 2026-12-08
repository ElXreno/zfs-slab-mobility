let
  zfsFile = name: ../patches/zfs/${name}.patch;
  kernelFile = name: ../patches/kernel/${name}.patch;

  spl = [
    "spl-no-reclaim-account"
    "spl-no-kswapd-wake"
    "spl-reap-all-cpus"
  ];

  arclru = spl ++ [
    "arc-folio-lru"
  ];

  readahead = [
    "update-pages-unfilled"
    "zpl-readahead-batch"
    "zpl-readahead-default"
  ];

  all = arclru ++ readahead;

  alone = [
    "arc-lru-deadlock-inject"
  ];

  named = all ++ alone;

  byName = builtins.listToAttrs (
    map (name: {
      inherit name;
      value = zfsFile name;
    }) named
  );

  unnamed = builtins.filter (
    file: !(builtins.elem (builtins.replaceStrings [ ".patch" ] [ "" ] file) named)
  ) (builtins.attrNames (builtins.readDir ../patches/zfs));
in
if unnamed != [ ] then
  throw "patches/zfs holds files no list in nix/patches.nix names: ${builtins.concatStringsSep ", " unnamed}"
else
  {
    zfs = {
      spl = map zfsFile spl;
      arclru = map zfsFile arclru;
      readahead = map zfsFile readahead;
      all = map zfsFile all;
      each = byName;
      names = {
        inherit
          spl
          arclru
          readahead
          all
          alone
          ;
      };
    };

    kernel = {
      compaction-large-folio = kernelFile "compaction-large-folio";
    };
  }
