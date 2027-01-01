# Kokoro-82M text-to-speech on luna's GPU: T3 Code's spoken replies and call
# mode, at OpenAI's POST /v1/audio/speech (_kokoro/server.py). Local because Gemini's
# free tier is 10 replies a day.
#
# torch-bin, not nixpkgs' torch: CPU torch read 12s of speech in 37s on luna,
# and a CUDA source build isn't cached. Overriding torch for the whole python
# set only rebuilds the pure-python handful between torch and kokoro (their
# tests off; they'd pull in more torch dependents), except torchvision, which
# compiled against torch-bin for over an hour until it got the -bin too.
#
# Weights and voices are pinned at one Hugging Face revision, so nothing
# downloads at runtime. English voices only. No auth: localhost only.
{...}: {
  flake.nixosModules."services.kokoro" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.kokoro;

    noChecks = p: p.overridePythonAttrs (_: {
      doCheck = false;
      doInstallCheck = false;
    });
    # The CUDA wheels' METADATA carries a local version (2.15.0+cu132), which
    # nixpkgs' new pythonMetadataCheckHook rejects against version = "2.15.0".
    # Nothing upstream for torch-bin yet; other packages take the same opt-out
    # (https://github.com/NixOS/nixpkgs/pull/608094). Drop once nixpkgs'
    # torch-bin/torchvision-bin set dontCheckPythonMetadata or the hook ignores
    # local versions. torch-bin itself, not just torch: torchvision-bin takes it
    # by that name.
    skipMetadataCheck = p: p.overridePythonAttrs (_: {dontCheckPythonMetadata = true;});
    python = pkgs.python3.override {
      packageOverrides = self: super:
        {
          torch-bin = skipMetadataCheck super.torch-bin;
          torchvision-bin = skipMetadataCheck super.torchvision-bin;
          torch = self.torch-bin;
          torchvision = self.torchvision-bin;
        }
        // lib.genAttrs [
          "iopath"
          "fvcore"
          "optuna"
          "wandb"
          "spacy-loggers"
          "spacy"
          "curated-transformers"
          "spacy-curated-transformers"
          "safetensors"
          "transformers"
          "kokoro"
        ] (name: noChecks super.${name});
    };
    env = python.withPackages (p: [p.kokoro p.soundfile p.spacy-models.en_core_web_sm]);

    revision = "f3ff3571791e39611d31c381e3a41a3af07b4987";
    hf = path: sha256:
      pkgs.fetchurl {
        url = "https://huggingface.co/hexgrad/Kokoro-82M/resolve/${revision}/${path}";
        inherit sha256;
      };
    # name -> the LFS sha256 Hugging Face lists for voices/<name>.pt.
    voices = lib.importJSON ./_kokoro/voices.json;
    modelDir = pkgs.linkFarm "kokoro-82m" ([
        {
          name = "config.json";
          path = hf "config.json" "0zy18fdnn68mpqis8jdd1mx9s81y8ihf3z847pq2n1rv83i03fss";
        }
        {
          name = "kokoro-v1_0.pth";
          path = hf "kokoro-v1_0.pth" "496dba118d1a58f5f3db2efc88dbdc216e0483fc89fe6e47ee1f2c53f18ad1e4";
        }
      ]
      ++ lib.mapAttrsToList (voice: hash: {
          name = "voices/${voice}.pt";
          path = hf "voices/${voice}.pt" hash;
        })
        voices);
  in {
    options.myNixOS.services.kokoro = {
      enable = lib.mkEnableOption "Kokoro-82M text-to-speech on the GPU, at localhost";
      voices = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        readOnly = true;
        default = builtins.attrNames voices;
        description = "The voices the server has, for typing options that pick one.";
      };
      url = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = "http://127.0.0.1:${toString config.port-selector.ports.kokoro}";
        description = "Where the server listens.";
      };
    };

    config = lib.mkIf cfg.enable {
      port-selector.auto-assign = ["kokoro"];

      systemd.services.kokoro = {
        description = "Kokoro-82M text-to-speech";
        wantedBy = ["multi-user.target"];
        after = ["network.target"];
        environment = {
          KOKORO_MODEL_DIR = modelDir;
          KOKORO_PORT = toString config.port-selector.ports.kokoro;
          # misaki's G2P never needs the network once en_core_web_sm is in the env.
          HF_HUB_OFFLINE = "1";
          HOME = "/var/cache/kokoro";
        };
        serviceConfig = {
          ExecStart = "${env}/bin/python ${./_kokoro/server.py}";
          # Loading the model and warming CUDA up happens before the server binds.
          TimeoutStartSec = "5min";
          DynamicUser = true;
          SupplementaryGroups = ["render" "video"];
          CacheDirectory = "kokoro";
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
    };
  };
}
