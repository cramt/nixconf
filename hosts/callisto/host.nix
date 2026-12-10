# Flake-level knobs for callisto. Everything else about the host lives in
# configuration.nix / home.nix.
{ ... }:
{
  # 4 cores / 8 threads, 15G and nothing else to do: two jobs fit without OOMing.
  builder = { maxJobs = 2; grpc = true; };
}
