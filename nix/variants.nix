{ pkgs, lib }:

let
  ccache = import ./ccache.nix { inherit pkgs; };
  patches = import ./patches.nix;

  kernelPatch = name: {
    inherit name;
    patch = patches.kernel.${name};
  };

  mkVariant =
    {
      largeFolioCompaction ? false,
      noReclaimAccount ? false,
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
          patches = (old.patches or [ ]) ++ zfsExtra;
          configureFlags = (old.configureFlags or [ ]) ++ lib.optional zfsDebug "--enable-debug";
        });
      }
    );
in
{
  stock = mkVariant { };

  separation = mkVariant { noReclaimAccount = true; };

  splReap = mkVariant {
    noReclaimAccount = true;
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
