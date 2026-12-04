#!/usr/bin/env bash
set -e
set -o pipefail

# Print the default diagram file name, used when a diagram would otherwise be
# written to a terminal: <infrastructure>-<environment>-<audience>-YYYY-MM-DD.<format>
#
# The audience is part of the name so that a client and an engineer run on the
# same day never write to the same file. Characters outside [A-Za-z0-9._-] in
# the names become '-', so the file always lands in the current directory.
#
# @usage  diagram_default_output -i <infrastructure> -e <environment> -a <audience> -f <format>
function diagram_default_output {
  local infrastructure="" environment="" audience="" format="" opt
  local OPTIND=1

  while getopts "i:e:a:f:" opt
  do
    case $opt in
      i) infrastructure=$OPTARG ;;
      e) environment=$OPTARG ;;
      a) audience=$OPTARG ;;
      f) format=$OPTARG ;;
      *) return 1 ;;
    esac
  done

  local name
  name="$infrastructure-$environment-$audience-$(date +%F)"
  printf '%s.%s\n' "${name//[^A-Za-z0-9._-]/-}" "${format//[^A-Za-z0-9]/-}"
}
