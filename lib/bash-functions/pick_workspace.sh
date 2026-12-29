#!/usr/bin/env bash
set -e
set -o pipefail

# Choose a Terraform workspace, or all of them, from `terraform workspace list`
# output
#
# The menu is shown even for a single workspace: the callers deploy to whatever
# is returned, so nothing is chosen on the user's behalf. The caller checks for
# a terminal first, as what to do without one differs from command to command
#
# fzf is used when it is installed and DALMATIAN_FZF_ENABLED is not 0, falling
# back to a numbered `select` menu. Everything the user sees is written to
# stderr so that the choice is the only thing on stdout
#
# @usage WORKSPACE="$(pick_workspace "$WORKSPACE_LIST" "Select an account")"
# @param $1 Output of `terraform workspace list`
# @param $2 Prompt to show
# @return string  the chosen workspace name, or `all`
function pick_workspace {
  local WORKSPACE_LIST="$1"
  local PROMPT="$2"
  local WORKSPACES=()
  local workspace
  local OPT=""
  local PS3

  while read -r workspace
  do
    if [[ -n "$workspace" && "$workspace" != "default" ]]
    then
      WORKSPACES+=("$workspace")
    fi
  done <<< "${WORKSPACE_LIST//\*/ }"

  if [ "${#WORKSPACES[@]}" -eq 0 ]
  then
    err "No workspaces to choose from"
    return 1
  fi
  WORKSPACES+=("all")

  if [[ "${DALMATIAN_FZF_ENABLED:-1}" == "1" ]] && command -v fzf > /dev/null
  then
    # A cancelled fzf exits non-zero, which would otherwise abort the caller
    # before it can report that nothing was chosen
    OPT="$(printf '%s\n' "${WORKSPACES[@]}" | fzf --height 40% --reverse --header "$PROMPT (esc to quit)")" || true
  else
    PS3="$PROMPT (1-${#WORKSPACES[@]}): "
    select OPT in "${WORKSPACES[@]}"
    do
      if [ -n "$OPT" ]
      then
        break
      fi
      echo "Invalid selection" >&2
    done || true
  fi

  if [ -z "$OPT" ]
  then
    err "No workspace selected"
    return 1
  fi

  echo "$OPT"
}
