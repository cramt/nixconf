# Google AI Studio (Gemini API) key, op://Homelab/GoogleAIStudio/apiKey.
# Only hosts that call Gemini turn this on (an unused secret is just exposure):
# today that's every T3 Code server, through myNixOS.services.t3code.gemini,
# for dictation and spoken replies. Readers use
# `config.myNixOS.secrets.googleAiStudioApiKey.path`.
{...}: {
  flake.nixosModules."security.google-ai-studio" = {
    config,
    lib,
    ...
  }: {
    options.myNixOS.googleAiStudio.enable = lib.mkEnableOption "the Google AI Studio API key secret";

    config = lib.mkIf config.myNixOS.googleAiStudio.enable {
      # Group-readable so user-level tools running as cramt can use it too.
      myNixOS.secrets.googleAiStudioApiKey = {
        reference = "op://Homelab/GoogleAIStudio/apiKey";
        mode = "0640";
        group = (import ../../myLib/secrets.nix).group;
      };
    };
  };
}
