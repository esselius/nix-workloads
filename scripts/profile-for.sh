#!/usr/bin/env bash
# Print the Colima profile for a workload's placed dev host.
# Usage: scripts/profile-for.sh <env> <workload>
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <env> <workload>" >&2
  exit 2
fi

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

# shellcheck disable=SC2016 # ${env}/${name} are Nix variables, not shell.
profile="$(
  PROFILE_ENV="$1" PROFILE_NAME="$2" nix eval --raw --impure --expr '
    let
      i = import ./inventory.nix;
      env = builtins.getEnv "PROFILE_ENV";
      name = builtins.getEnv "PROFILE_NAME";
      host = i.envs.${env}.hosts.${i.hostFor env name};
    in
    host.colimaProfile or host.remote
  '
)"
printf '%s\n' "$profile"
