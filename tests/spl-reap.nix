{
  pkgs,
  lib,
  variants,
}:

{
  variant,
  seed ? 1,
  memoryMB ? 4096,
  cores ? 8,
  expectDrained ? true,
}:

let
  name = "spl-reap-${variant}-seed${toString seed}";
  py = b: if b then "True" else "False";
in
(pkgs.testers.runNixOSTest {
  inherit name;

  nodes.machine = {
    virtualisation = {
      memorySize = memoryMB;
      inherit cores;
      diskSize = 4096;
      emptyDiskImages = [
        {
          size = 8192;
          driveConfig.driveExtraOpts.cache = "unsafe";
        }
      ];
    };

    boot = {
      kernelPackages = variants.${variant};
      supportedFilesystems = [ "zfs" ];
      kernelParams = [
        "nokaslr"
        "hung_task_panic=1"
        "hung_task_timeout_secs=45"
      ];
      kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
    };

    networking.hostId = "deadbeef";
    environment.systemPackages = [
      pkgs.fio
      pkgs.python3Minimal
    ];

    documentation.enable = false;
    services.udisks2.enable = false;
  };

  testScript = ''
    import json
    import os
    import time
    from datetime import timedelta

    BIN = "/run/current-system/sw/bin"
    out = os.environ["out"]
    os.makedirs(out, exist_ok=True)

    def zio_comb_bytes():
        text = machine.succeed("cat /proc/spl/kmem/slab")
        slab_bytes = 0
        obj_bytes = 0
        for line in text.splitlines()[2:]:
            parts = line.split()
            if len(parts) < 5 or not parts[0].startswith("zio_buf_comb_"):
                continue
            if parts[2] == "-":
                continue
            slab_bytes += int(parts[2])
            obj_bytes += int(parts[3])
        return slab_bytes, obj_bytes

    def kernel_is_quiet(where):
        said = machine.succeed(
            "dmesg | grep -E 'BUG:|Oops:|WARNING: .*(mm/|zfs/|spl/)|kernel BUG at"
            "|list_del corruption|list_add corruption|refcount_t|blocked for more than' || true"
        )
        assert not said.strip(), f"kernel complained during {where}:\n{said}"

    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("modprobe zfs")
    machine.succeed("zpool create -f -o ashift=12 tank /dev/vdb")
    machine.succeed("zfs create -o recordsize=128k -o compression=zstd-3 -o atime=off tank/comp")

    machine.succeed(
        f"{BIN}/fio --name=fill --filename=/tank/comp/file --size=2G --rw=write --bs=128k"
        " --ioengine=psync --refill_buffers=1 --numjobs=${toString cores} --end_fsync=1 --output=/dev/null",
        timeout=timedelta(seconds=600),
    )
    machine.succeed("sync; zpool sync tank")
    slab_warm, obj_warm = zio_comb_bytes()

    machine.succeed("zpool export tank")
    slab_exported, obj_exported = zio_comb_bytes()

    machine.succeed(
        "python3 -c '"
        "import time\n"
        "def avail_mb():\n"
        "    for line in open(\"/proc/meminfo\"):\n"
        "        if line.startswith(\"MemAvailable:\"):\n"
        "            return int(line.split()[1]) // 1024\n"
        "    return 0\n"
        "chunks = []\n"
        "page = bytes([1]) * (16 * 1048576 // 4096)\n"
        "while avail_mb() > 48:\n"
        "    try:\n"
        "        b = bytearray(16 * 1048576)\n"
        "        b[0::4096] = page\n"
        "        chunks.append(b)\n"
        "    except MemoryError:\n"
        "        break\n"
        "print(\"pressure_avail_mb:\", avail_mb(), \"chunks:\", len(chunks))\n"
        "time.sleep(5)\n"
        "chunks.clear()\n"
        "'",
        timeout=timedelta(seconds=120),
    )
    time.sleep(1)
    slab_after, obj_after = zio_comb_bytes()
    kernel_is_quiet("spl-reap")

    result = {
        "name": "${name}",
        "variant": "${variant}",
        "expect_drained": ${py expectDrained},
        "slab_warm": slab_warm,
        "obj_warm": obj_warm,
        "slab_exported": slab_exported,
        "obj_exported": obj_exported,
        "slab_after": slab_after,
        "obj_after": obj_after,
    }
    print(json.dumps(result))
    with open(os.path.join(out, "result.json"), "w") as f:
        json.dump(result, f, indent=1)

    assert slab_exported >= 32 * 1048576, (
        f"zio_buf_comb_* only held {slab_exported} bytes after export, workload did not populate magazines"
    )
    if ${py expectDrained}:
        assert obj_after == 0 and slab_after <= 8 * 1048576, (
            f"zio_buf_comb_* still held {slab_after} bytes ({obj_after} obj bytes) after reap on ${toString cores} CPUs"
        )
    else:
        assert slab_after >= 16 * 1048576 and obj_after > 0, (
            f"stock baseline drained to {slab_after} bytes ({obj_after} obj bytes), expected remote CPU magazines to stay pinned"
        )
  '';
}).overrideTestDerivation
  ((import ./_vm.nix).ramTest { })
