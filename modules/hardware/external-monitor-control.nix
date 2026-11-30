# DDC/CI monitor control through ddcutil.
#
# Not services.ddccontrol: that loads the ddcci/ddcci_backlight kernel driver,
# which claims the monitor's DDC address and fights ddcutil for the bus
# (https://www.ddcutil.com/kernel_module/), making monitor-kvm's input switch
# lag. It never registered a backlight for our monitors anyway.
{ ... }: {
  flake.nixosModules."features.external-monitor-control" = { config, lib, pkgs, ... }: {
    options.myNixOS.external-monitor-control.enable = lib.mkEnableOption "myNixOS.external-monitor-control";
    config = lib.mkIf config.myNixOS.external-monitor-control.enable {
      hardware.i2c.enable = true;
      environment.systemPackages = [ pkgs.ddcutil ];
    };
  };
}
