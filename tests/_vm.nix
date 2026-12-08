{
  ramTest =
    {
      minShmMB ? 12288,
    }:
    old: {
      allowSubstitutes = false;
      buildCommand = ''
        if [ -d /dev/shm ] && [ "$(df -Pm /dev/shm | awk 'NR==2{print $4}')" -ge ${toString minShmMB} ]; then
          export TMPDIR=/dev/shm
          export XDG_RUNTIME_DIR=/dev/shm
          echo "vm-ram: using /dev/shm tmpfs for VM disk images"
        fi
      ''
      + (old.buildCommand or "");
    };
}
