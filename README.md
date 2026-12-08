# zfs-slab-mobility

Why a machine running ZFS ends up with plenty of free memory and none of it in
large enough pieces, how ARC memory integrates with Linux page-cache reclaim,
and the VM stand that proves it without kernel patches.

## The short version

Stock OpenZFS on Linux has three compounding memory-management problems:

1. **Pageblock mixing**: SPL turns `KMC_RECLAIMABLE` into `SLAB_RECLAIM_ACCOUNT`,
   and scatter ABD allocates chunks with `__GFP_RECLAIMABLE`. The buddy allocator
   places both into the same `Reclaimable` pageblocks, so long-lived slab objects
   pin freed ABD pageblocks out of reach of high-order allocations.
2. **Invisible ARC**: ARC data sits outside the Linux page cache, so `MemAvailable`
   is blind to it and MGLRU cannot balance ARC eviction against anonymous memory
   or file cache. Under memory bursts, Linux either swaps live processes or
   collapses the ARC through the shrinker.
3. **Per-CPU SPL magazine retention**: `spl_kmem_cache_reap_now()` only drains
   the magazine of the CPU it happens to run on, leaving idle `zio_buf_comb_*`
   objects pinned in every other CPU's magazine indefinitely.

## What is here

### OpenZFS patches (`patches/zfs/`, zero kernel patches, zero GPL-only symbols)

All patches target stock OpenZFS 2.4.x and compile cleanly under CDDL against
unmodified Linux 6.12 LTS and Linux 7.3 kernels:

- `spl-no-reclaim-account.patch` removes `SLAB_RECLAIM_ACCOUNT` from SPL slab
  caches so metadata slabs stop mixing with data chunks.
- `spl-no-kswapd-wake.patch` clears `__GFP_KSWAPD_RECLAIM` on SPL vmalloc slab
  growth so growing a `zio_buf_comb_*` cache does not wake kswapd to shrink ARC.
- `spl-reap-all-cpus.patch` adds a per-magazine spinlock and drains all possible
  CPUs' magazines in bounded stack batches during `spl_kmem_cache_reap_now()`.
- `arc-folio-lru.patch` keeps clean scatter ARC buffers as movable page-cache
  folios on hidden per-order anonymous inodes (`zfs_arc` pseudo-fs):
  - Uses only plain `EXPORT_SYMBOL` APIs (`add_to_page_cache_lru`,
    `folio_set_referenced`, `folio_mark_accessed`, `folio_detach_private`,
    `generic_error_remove_folio`).
  - One anonymous inode and `struct ida` per folio order (`0..MAX_PAGECACHE_ORDER`),
    with indices freed in `a_ops->free_folio`, bounding `radix_tree_node` slab.
  - `mapping_set_folio_order_range(mapping, o, o)` plus non-reclaim mapping GFP
    mask prevent `__folio_split()` from creating order-0 orphan folios while
    keeping `GFP_NOIO`/`PF_MEMALLOC_NOIO` reclaim working.
  - Prelocks header buffers (`b_pabd` and `b_rabd`) and uses
    `multilist_sublist_trylock_obj()` to prevent reclaim deadlocks and eviction
    stalls under compaction.
  - Exposes module parameter `zfs_abd_lru_enable` (default `1`) as a runtime
    kill switch.
- `update-pages-unfilled.patch`, `zpl-readahead-batch.patch`,
  `zpl-readahead-default.patch` fill mmap readahead batches from one dbuf hold
  without range-lock deadlocks and restore the kernel default readahead window.
- `arc-lru-deadlock-inject.patch` (test-only, `ZFS_DEBUG`) deterministically
  reproduces the two-buffer reclaim lock-order hazard.

### Optional Linux MM patch (`patches/kernel/`)

- `compaction-large-folio.patch` is an independent `linux-mm` patch addressing
  large-folio compaction isolation/migration blind spots. OpenZFS does not
  depend on it; stock Linux 7.3.7 and 6.12.120 run `arc-folio-lru` unmodified.

### Tools and VM suites

- `packages/fragview` classifies pageblocks from `/proc/kpageflags` snapshots.
- `packages/fragload`, `packages/fragcheck`, `packages/fragspike`,
  `packages/mmapcheck` generate deterministic workloads.
- `packages/slabwho` maps slab pages to their owning `kmem_cache` (Linux 7.x).
- `tests/` splits checks by topic (`suite-arclru.nix`, `suite-spl.nix`,
  `suite-readahead.nix`, `suite-compaction.nix`). VM disk images run inside
  `/dev/shm` tmpfs automatically when enough `/dev/shm` headroom is present
  (`tests/_vm.nix`), avoiding host SSD wear and host ARC pollution.

## Measured (Linux 7.3.7 & 6.12.120, OpenZFS 2.4.4)

### Fragmentation (`highorder`, 3-seed median on stock Linux 7.3.7)

| metric | separation (stock kernel) | arclru (stock kernel, 0 kernel patches) | arclruCompaction (+ `compaction-large-folio`) |
|---|---|---|---|
| hostage blocks | 29 | 0 (-100%) | 9 (-69%) |
| pinned | 54.3 MiB | 0 B (-100%) | 17.8 MiB (-67%) |
| Movable / Reclaimable blocks | 300 / 2514 | 2795 / 18 | 2795 / 17 |
| free at order 10 | 500 | 556 (+11%) | 569 (+14%) |
| unusable order-10 | 19% | 11% (-43%) | 9% (-51%) |

### Reclaim, fairness, and bug-fix gates

- **`arc-lru` (Linux 7.3.7, 3 GiB anon hog)**: `stock` swapped 157,960 pages
  (`avail_delta` 104 MiB); `arclru` swapped 0 pages, kept 2.41 GiB ARC, and
  exposed 3.92 GiB in `MemAvailable`.
- **`arc-lru-lts` (Linux 6.12.120 LTS, 0 kernel patches)**: `stockLts` swapped
  247,725 pages (ARC dropped to 773 MiB); `arclruLts` swapped 0 pages, kept
  2.45 GiB ARC, and exposed 3.26 GiB in `MemAvailable`.
- **`arc-lru-memcg` (3 seeds, 0 kernel patches)**: `stale_kept_permille = 0` on
  all 3 seeds, zero `filemap_add_folio` warnings.
- **`lru-health`**: `orphan_before == orphan_after` (0 split orphans across
  compaction rounds), `radix_tree_node` bounded at 2.5 MiB after 315k joins,
  runtime `zfs_abd_lru_enable` toggle `1 -> 0 -> 1`, clean `modprobe -r zfs`.
- **`spl-reap` (8 vCPUs)**: after pool export and memory pressure, `stock` left
  40.1 MiB (`10.6 MiB` objects) pinned in `zio_buf_comb_*` remote CPU magazines;
  `splReap` and `arclru` drained to `0 B`.
- **`evict-stall`**: 0 stuck tasks across all 5 variants (`arclru`,
  `arclru-sub4`, `arclru-rs1m`, `arclruCompaction`, `stock`). Note that under
  extreme compaction + reclaim churn, stock-kernel `arclru` completed 43 rounds
  vs 35 on `arclruCompaction` (23% higher throughput, 374k vs 117.7M
  `__folio_split` attempts).
- **KASAN + `DEBUG_VM` + `DEBUG_LIST` + `ZFS_DEBUG`**: `arc-lru-kasan`,
  `bclone-kasan`, and `arc-lru-reclaim-spike-kasan` all pass with zero warnings.

## Running checks

```console
$ nix build -j2 --no-link .#checks.x86_64-linux.lru-health .#checks.x86_64-linux.spl-reap .#checks.x86_64-linux.arc-lru
$ nix build -j1 --no-link .#checks.x86_64-linux.evict-stall
```

Run `evict-stall` with `-j1` when using `/dev/shm` tmpfs, as each guest writes
~35 GiB to its pool image. Custom kernel variants (`arclruCompaction`, `kasan`)
use `/nix/ccache` when exposed via `nix.settings.extra-sandbox-paths`.
