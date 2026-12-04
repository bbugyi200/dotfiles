# Agent shells have no terminal for sudo passwords; hidden sudo aliases fail and mail root.
# The raw-sudo hook cannot see sudo until the shell expands these aliases.

function _sase_agent_alias_guard() {
  if [[ -z "${SASE_AGENT:-}" && -z "${CLAUDECODE:-}" ]]; then
    return 0
  fi

  zmodload zsh/parameter

  local alias_name alias_value
  for alias_name in ${(k)aliases}; do
    alias_value="${aliases[$alias_name]}"
    if [[ "${alias_value}" =~ '(^|[[:space:];|&()])(sudo|doas|pkexec)([[:space:];|&()]|$)' ]]; then
      unalias -- "${alias_name}"
    fi
  done

  for alias_name in ${(k)galiases}; do
    alias_value="${galiases[$alias_name]}"
    if [[ "${alias_value}" =~ '(^|[[:space:];|&()])(sudo|doas|pkexec)([[:space:];|&()]|$)' ]]; then
      unalias -- "${alias_name}"
    fi
  done
}

_sase_agent_alias_guard
unfunction _sase_agent_alias_guard
