# Optional and experimental. Source this file from an interactive zsh.
# Set ARRIVE_CLI to the full path to arrivectl if it is not on PATH.
[[ -o interactive ]] || return 0
autoload -Uz add-zsh-hook
typeset -g _arrive_cli=${ARRIVE_CLI:-${commands[arrivectl]-}}
if [[ ! -f $_arrive_cli || ! -x $_arrive_cli ]]; then
  print -u2 -- 'Arrive needs arrivectl on PATH or an executable ARRIVE_CLI path.'
  return 1
fi
# Resolve a relative override once, even if the shell later changes directory.
_arrive_cli=${_arrive_cli:a}

_arrive_prompt() {
  local -i result=$?
  emulate -L zsh
  [[ -n ${_arrive_fd-} ]] || return 0
  local outcome=F
  case $result in
    0) outcome=S ;;
    129|130|131|143) outcome=C ;;
    145|146|149|150) outcome=X ;; # Suspended or ambiguous. Allow Lost.
  esac
  # A dead observer closes its pipe. Avoid terminating the interactive
  # shell or triggering its user's PIPE trap when reporting the result.
  setopt localtraps
  trap '' PIPE
  print -rn -u $_arrive_fd -- $outcome 2>/dev/null || :
  exec {_arrive_fd}>&-
  unset _arrive_fd
  return 0
}

# Runs inside the existing async process substitution. Only the opaque
# signature reaches arrivectl. Keep selectors in sync with RunContext.swift.
_arrive_signature() {
  [[ ${ARRIVE_DISABLE_LEARNING-} != 1 ]] || return 0
  local tool=$1 word
  shift
  case $tool in
    npx|bunx)
      while [[ $1 == -* ]]; do
        word=$1
        shift
        [[ $word == -- ]] && break
        case $word in
          -p|--package|--prefix|--chdir) (( $# )) || return 0; shift ;;
        esac
      done
      [[ -n $1 && $1 != *[:@]* ]] || return 0
      tool=${1:t}
      shift ;;
    python|python[23]|python[23].<->|pypy|pypy[23])
      while [[ $1 == (-u|-B|-O|-OO|-q|-I) ]]; do shift; done
      [[ $1 == -m && ${#2} -le 64 && $2 =~ '^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$' ]] || return 0
      tool=$2
      shift 2 ;;
    git)
      while [[ $1 == -C || $1 == -c ]] && (( $# >= 2 )); do shift 2; done ;;
  esac
  local -a fields
  fields=("$tool")
  case $tool in
    npm|pnpm|yarn|bun|deno|make|gmake|git|swift|cargo|go|docker|podman|brew|pip|pip3|uv|gradle|mvn|rails|vite|bazel|just|task|gh|kubectl)
      while [[ $1 == -* ]]; do
        case $1 in
          -v|-q|--silent|--quiet|--verbose|--release|-s|-j<->|-*=*) shift ;;
          -j) shift; [[ $1 == <-> ]] && shift ;;
          *) break ;;
        esac
      done
      while (( $# && $#fields <= 2 )); do
        [[ ${#1} -le 32 && $1 =~ '^[A-Za-z][A-Za-z0-9_-]*$' ]] || break
        fields+=("$1")
        case $tool:$1 in
          make:*|gmake:*|gradle:*|mvn:*|*:run|*:run-script|*:exec|*:compose|*:package|*:tool|*:workspace|*:remote|*:submodule|*:pr|*:repo|*:workflow) shift ;;
          *) break ;;
        esac
      done ;;
  esac
  (( $#fields > 1 )) || [[ $tool != "$name" ]] || return 0
  local digest
  digest=$(builtin print -rn -- "${(pj:\0:)fields}" | /sbin/sha256 -q) || return 0
  [[ $digest =~ '^[a-f0-9]{64}$' ]] && signature=("$digest")
}

_arrive_before() {
  emulate -L zsh
  [[ -n ${_arrive_fd-} ]] && return 0
  # $3 has aliases expanded. Reject shell syntax, pipelines, detached jobs,
  # assignments and wrappers instead of inferring what they might execute.
  # Keep the regex below from changing the user's last match.
  local IFS=$' \t\n'
  local MATCH MBEGIN MEND
  local -a match mbegin mend
  local line=${3:-$1}
  [[ $line =~ '^[a-zA-Z0-9_./+-]+([ ][a-zA-Z0-9_./+=:@,% -]*)?$' ]] || return 0
  local program=${line%% *}
  local name=${program:t}
  # The simple-command check above excludes quoting and shell constructs.
  # Inspect operands locally only. Never evaluate them or send them to Arrive.
  local -a operands
  operands=( ${=line} )
  shift operands
  local -a leading
  leading=("${operands[@]:0:16}")
  local flag
  case $name in
    arrivectl|env|sudo|nohup|xargs|nice|sh|bash|zsh|fish|exec|time) return 0 ;;
    vi|vim|nvim|emacs|nano|micro|hx|less|more|man|ssh|sftp|tmux|screen) return 0 ;;
    top|htop|btop|watch|fzf|lazygit|claude|codex|ipython|ipython3|irb) return 0 ;;
    git)
      while [[ $operands[1] == -C || $operands[1] == -c ]] && (( $#operands >= 2 )); do
        shift 2 operands
      done
      case $operands[1] in
        commit|rebase|merge|tag)
          # Editor pauses can be arbitrarily long. Keep explicit messages
          # and non-editing invocations eligible for tracking.
          local nonediting=0
          for flag in "${operands[@]}"; do
            case $flag in
              --) break ;;
              -m*|-am*|-F*|-C*|--message|--message=*|--file|--file=*|--reuse-message*|--no-edit)
                nonediting=1; break ;;
            esac
          done
          (( nonediting )) || return 0 ;;
      esac ;;
    psql|mysql|mongosh)
      # A connection string alone still opens a database shell.
      local batch=0
      for flag in "${operands[@]}"; do
        case $name:$flag in
          psql:-[cf]*|psql:--command|psql:--command=*|psql:--file|psql:--file=*|\
          mysql:-e*|mysql:--execute|mysql:--execute=*|\
          mongosh:-f|mongosh:--file|mongosh:--file=*|mongosh:--eval|mongosh:--eval=*|mongosh:*.js)
            batch=1; break ;;
        esac
      done
      (( batch )) || return 0 ;;
    sqlite3|redis-cli)
      # sqlite3 needs SQL after the database path. redis-cli needs a command.
      while (( $#operands )); do
        case $operands[1] in
          -h|-p|-a|-u|-n|--user|--pass|-init|-cmd|-separator|-newline|-nullvalue)
            (( $#operands >= 2 )) || return 0
            shift 2 operands ;;
          -*) shift operands ;;
          *) break ;;
        esac
      done
      (( $#operands )) || return 0
      [[ $name == sqlite3 && $#operands == 1 ]] && return 0 ;;
    docker)
      if [[ $operands[1] == run || $operands[1] == exec ]]; then
        shift operands
        while (( $#operands )); do
          case $operands[1] in
            -i|-it|-ti|-dit|--interactive|--interactive=true) return 0 ;;
            -e|--env|-v|--volume|-u|--user|-w|--workdir|-p|--publish|--name|--network|--entrypoint)
              (( $#operands >= 2 )) || break
              shift 2 operands ;;
            -*) shift operands ;;
            *) break ;;
          esac
        done
      fi ;;
    npm) [[ $operands[1] == run && $operands[2] == dev ]] && return 0 ;;
    vite) [[ $operands[1] != build && $operands[1] != optimize ]] && return 0 ;;
    rails) [[ $operands[1] == s || $operands[1] == server ]] && return 0 ;;
    python|python[23]|python[23].<->|pypy|pypy[23]|node|nodejs|ruby|lua|php)
      # Skip REPLs. Still track simple scripts and module runs, including
      # commands with leading options like python -u script.py.
      while (( $#operands )); do
        case $operands[1] in
          -|--interactive) return 0 ;;
          -i) [[ $name == ruby ]] || return 0; shift operands ;;
          -a) [[ $name == php ]] && return 0; shift operands ;;
          -*) shift operands ;;
          *) break ;;
        esac
      done
      (( $#operands )) || return 0 ;;
  esac
  # ARRIVE_ZSH_IGNORE="tool1 tool2" extends the list with literal basenames.
  local ignored
  for ignored in ${=ARRIVE_ZSH_IGNORE}; do
    [[ $name == "$ignored" ]] && return 0
  done
  [[ $(whence -w -- "$program") == *': command' ]] || return 0
  # Keep hashing off the prompt path. No raw operands enter the observer's
  # argv, environment, status pipe, or activity messages.
  typeset -g _arrive_fd
  exec {_arrive_fd}> >(
    local -a signature
    _arrive_signature "$name" "${leading[@]}" 2>/dev/null
    exec "$_arrive_cli" _observe-zsh "$$" "$name" "${signature[@]}" >/dev/null 2>&1
  )
  return 0
}

arrive-disable() {
  emulate -L zsh
  add-zsh-hook -d preexec _arrive_before
  add-zsh-hook -d precmd _arrive_prompt
  if [[ -n ${_arrive_fd-} ]]; then
    exec {_arrive_fd}>&-
    unset _arrive_fd
  fi
  unset _arrive_cli
}
add-zsh-hook preexec _arrive_before
add-zsh-hook precmd _arrive_prompt
