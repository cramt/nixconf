# The three HDDs and the mergerfs pool over them (slow: no heavy IO through
# /external_storage). Not on disko: they're data disks it must never format.
{pkgs, ...}: {
  fileSystems."/mnt/amirani" = {
    device = "/dev/disk/by-uuid/fc155353-2c26-40f4-992a-204b174c270c";
    fsType = "ext4";
    options = [
      "users"
      "nofail"
    ];
  };
  fileSystems."/mnt/titan" = {
    device = "/dev/disk/by-uuid/37eaa6ae-251c-49b4-afc4-5824c26b0cde";
    fsType = "ext4";
    options = [
      "users"
      # `users` implies noexec, which makes titan unusable as a home for
      # Quartus: not just the installer, but quartus_map/quartus_fit and every
      # other tool would refuse to run from here. Must come after `users` to
      # override it. The other pool branches stay noexec -- only titan holds
      # anything meant to be executed.
      "exec"
      "nofail"
    ];
  };
  fileSystems."/mnt/phoebe" = {
    device = "/dev/disk/by-uuid/e383424c-bcda-4e10-bdcf-522feb8b7949";
    fsType = "ext4";
    options = [
      "users"
      "nofail"
    ];
  };

  environment.systemPackages = with pkgs; [
    mergerfs
  ];

  fileSystems."/external_storage" = {
    fsType = "fuse.mergerfs";
    device = "/mnt/amirani:/mnt/titan:/mnt/phoebe";
    options = [
      "cache.files=partial"
      "dropcacheonclose=true"
      "category.create=mfs"
      "fsname=/dev/mergerfs/external_storage"
      "nofail"
    ];
  };
}
