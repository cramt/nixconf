# What agents' shell commands trip over on this fleet, fixed from their own
# transcripts rather than guessed: 60 days of Claude Code tool errors on saturn,
# callisto and luna (2026-11-03..2027-01-02), mined by pairing every tool_use
# with its failed tool_result and classifying the error text.
{ ... }: {
  hmModules.features.agent-shell = { config, lib, pkgs, ... }: {
    options.myHomeManager.agent-shell.enable =
      lib.mkEnableOption "bash as Claude Code's Bash-tool shell, plus the CLIs agents kept reaching for"
      // { default = config.myHomeManager.claude-code.enable; };

    config = lib.mkIf config.myHomeManager.agent-shell.enable {
      # Claude Code runs Bash-tool commands in $SHELL, which is zsh here, but it
      # writes them as bash. zsh rejected 114 of them outright in the sample and
      # printed its error into another ~990 that still exited 0: almost all
      # NOMATCH on an unquoted glob (`grep --include=*.rs`, `ls x* 2>/dev/null`,
      # `?ref=` in a URL), then `$(( ))` and `[ a == b ]` differences. The human
      # keeps zsh; only the agent's commands move. CLAUDE_CODE_SHELL takes an
      # absolute bash/zsh path. A session variable because t3code captures the
      # environment through `zsh -i -c` and passes it to the CLI it spawns.
      home.sessionVariables.CLAUDE_CODE_SHELL = "${pkgs.bashInteractive}/bin/bash";

      # "command not found" in the same sample, in every host's transcripts:
      # file (17), lspci (4), bc (2, plus loops that kept going without it),
      # xxd (1). None of them is in any host's PATH.
      home.packages = [ pkgs.file pkgs.pciutils pkgs.bc pkgs.tinyxxd ];
    };
  };
}
