{ pkgs, lib }:

let
  ccache = import ./ccache.nix { inherit pkgs; };
  patches = import ./patches.nix;

  kernelPatch = name: {
    inherit name;
    patch = patches.kernel.${name};
  };

  zfsLinux73Patches =
    map
      (
        { rev, hash }:
        pkgs.fetchpatch {
          url = "https://github.com/openzfs/zfs/commit/${rev}.patch";
          inherit hash;
        }
      )
      [
        {
          rev = "a0411f54d70623ef381069ce02228ea0178f012d";
          hash = "sha256-Gtbj73mIlO1TyOLrDUNMBS2Uv9jS21JUJE5x0Zz1h80=";
        }
        {
          rev = "a43998ce267dc5446ddc9b889ad0e66c5fd24b94";
          hash = "sha256-14EJg8e04QMhl8T2cJgJG2RZjJsZfLcXNGXfCrivRd0=";
        }
        {
          rev = "6cfcaca86117e4d4f7feeb48c03b66fdb607ef2f";
          hash = "sha256-pn/rZdTzlSVNyEjWhQDeRUWW7jravAWiR79B4YiGmEs=";
        }
        {
          rev = "e75711679e7b2bd8b81ed2b3622130b1741e727d";
          hash = "sha256-4/MLbYQIV/SJEckUHLjh/jBWYhIRk9nU3lNfHRFUb2w=";
        }
        {
          rev = "8e0cdae6fa7651c13efe3b94f1000204b9ea6943";
          hash = "sha256-R31Jy6drV1XYueAKWN5IcProZlBItN1eNjSexsjpYsk=";
        }
      ];

  mkVariant =
    {
      largeFolioCompaction ? false,
      noReclaimAccount ? false,
      noKswapdWake ? false,
      splReapAllCpus ? false,
      arcLru ? false,
      readahead ? false,
      updatePagesGuard ? false,
      deadlockInject ? false,
      kasan ? false,
      zfsDebug ? false,
      lts ? false,
    }:
    let
      extraPatches = lib.optional largeFolioCompaction (kernelPatch "compaction-large-folio");

      deterministic = {
        SLAB_FREELIST_RANDOM = lib.mkForce lib.kernel.no;
        SHUFFLE_PAGE_ALLOCATOR = lib.mkForce lib.kernel.no;
      }
      // (
        if lts then
          { RANDOM_KMALLOC_CACHES = lib.mkForce lib.kernel.no; }
        else
          {
            KMALLOC_PARTITION_CACHES = lib.mkForce lib.kernel.no;
            KMALLOC_PARTITION_RANDOM = lib.mkForce lib.kernel.unset;
          }
      );

      base = if lts then pkgs.linux_6_12 else pkgs.linux_7_3;

      standConfig =
        deterministic
        // lib.optionalAttrs kasan {
          KASAN = lib.kernel.yes;
          KASAN_GENERIC = lib.kernel.yes;
          KASAN_OUTLINE = lib.kernel.yes;
          DEBUG_VM = lib.kernel.yes;
          DEBUG_LIST = lib.kernel.yes;
          PROVE_LOCKING = lib.kernel.no;
          DEBUG_LOCK_ALLOC = lib.kernel.no;
          DEBUG_MUTEXES = lib.kernel.no;
          DEBUG_RWSEMS = lib.kernel.no;
          DEBUG_SPINLOCK = lib.kernel.no;
        };

      kernel =
        if extraPatches == [ ] && !kasan then
          base
        else
          ccache.linkSource (
            base.override (
              prev:
              ccache.kernelArgs prev
              // {
                kernelPatches = base.kernelPatches ++ extraPatches;
                structuredExtraConfig = standConfig;
                ignoreConfigErrors = kasan;
              }
            )
          );

      zfsExtra =
        (
          if arcLru then
            patches.zfs.arclru
          else
            lib.optional noReclaimAccount patches.zfs.each.spl-no-reclaim-account
            ++ lib.optional noKswapdWake patches.zfs.each.spl-no-kswapd-wake
            ++ lib.optional splReapAllCpus patches.zfs.each.spl-reap-all-cpus
        )
        ++ lib.optional (updatePagesGuard && !readahead) patches.zfs.each.update-pages-unfilled
        ++ lib.optionals readahead (
          if updatePagesGuard then
            patches.zfs.readahead
          else
            [
              patches.zfs.each.zpl-readahead-batch
              patches.zfs.each.zpl-readahead-default
            ]
        )
        ++ lib.optional deadlockInject patches.zfs.each.arc-lru-deadlock-inject;

      packages = pkgs.linuxPackagesFor kernel;
    in
    packages.extend (
      final: prev: {
        slabwho = if lts then null else final.callPackage ../packages/slabwho/package.nix { };

        zfs_2_4 = prev.zfs_2_4.overrideAttrs (old: {
          patches =
            (old.patches or [ ])
            ++ lib.optionals (!lts && lib.hasPrefix "2.4.4" prev.zfs_2_4.version) zfsLinux73Patches
            ++ zfsExtra;
          postPatch =
            if !lts && lib.hasPrefix "2.4.4" prev.zfs_2_4.version then
              builtins.replaceStrings [ "Linux-Maximum: *7\\.2$" ] [ "Linux-Maximum: *7\\.3$" ] (
                old.postPatch or ""
              )
            else
              (old.postPatch or "");
          configureFlags = (old.configureFlags or [ ]) ++ lib.optional zfsDebug "--enable-debug";
        });
      }
    );
in
{
  stock = mkVariant { };

  separation = mkVariant { noReclaimAccount = true; };

  nokswapd = mkVariant {
    noReclaimAccount = true;
    noKswapdWake = true;
  };

  splReap = mkVariant {
    noReclaimAccount = true;
    noKswapdWake = true;
    splReapAllCpus = true;
  };

  arclru = mkVariant {
    arcLru = true;
    readahead = true;
    updatePagesGuard = true;
  };

  arclruCompaction = mkVariant {
    largeFolioCompaction = true;
    arcLru = true;
    readahead = true;
    updatePagesGuard = true;
  };

  kasan = mkVariant {
    arcLru = true;
    readahead = true;
    updatePagesGuard = true;
    kasan = true;
    zfsDebug = true;
  };

  inject = mkVariant {
    arcLru = true;
    readahead = true;
    updatePagesGuard = true;
    deadlockInject = true;
    zfsDebug = true;
  };

  stockRa = mkVariant {
    readahead = true;
    updatePagesGuard = true;
  };

  stockRaNoGuard = mkVariant {
    readahead = true;
    updatePagesGuard = false;
  };

  stockLts = mkVariant { lts = true; };

  stockLtsRa = mkVariant {
    lts = true;
    readahead = true;
    updatePagesGuard = true;
  };

  stockLtsRaNoGuard = mkVariant {
    lts = true;
    readahead = true;
    updatePagesGuard = false;
  };

  arclruLts = mkVariant {
    lts = true;
    arcLru = true;
    readahead = true;
    updatePagesGuard = true;
  };
}
