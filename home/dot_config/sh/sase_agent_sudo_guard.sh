# shellcheck shell=sh
# POSIX sh and zsh startup guard for raw privilege commands in SASE agent shells.
if [ -n "${SASE_AGENT:-}" ] || [ -n "${LC_SASE_AGENT:-}" ] || [ -n "${CLAUDECODE:-}" ]; then
  if [ -x "${HOME}/.local/libexec/sase-agent-guard/sudo" ]; then
    _sase_agent_guard_dir=${HOME}/.local/libexec/sase-agent-guard
    LC_SASE_AGENT=1
    export LC_SASE_AGENT

    _sase_agent_guard_rest=${PATH-}
    _sase_agent_guard_new=${_sase_agent_guard_dir}
    while :; do
      case ${_sase_agent_guard_rest} in
        *:*)
          _sase_agent_guard_entry=${_sase_agent_guard_rest%%:*}
          _sase_agent_guard_rest=${_sase_agent_guard_rest#*:}
          _sase_agent_guard_more=1
          ;;
        *)
          _sase_agent_guard_entry=${_sase_agent_guard_rest}
          _sase_agent_guard_more=0
          ;;
      esac

      if [ "${_sase_agent_guard_entry}" != "${_sase_agent_guard_dir}" ]; then
        _sase_agent_guard_new=${_sase_agent_guard_new}:${_sase_agent_guard_entry}
      fi

      [ "${_sase_agent_guard_more}" -eq 1 ] || break
    done

    PATH=${_sase_agent_guard_new}
    export PATH

    unset _sase_agent_guard_dir _sase_agent_guard_rest _sase_agent_guard_new
    unset _sase_agent_guard_entry _sase_agent_guard_more
  fi
fi
