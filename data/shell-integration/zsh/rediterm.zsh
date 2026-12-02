# RediTerm shell integration for zsh: marks prompts and commands (OSC 133)
# and reports the working directory (OSC 7) for prompt jumps, finished-command
# notices and new tabs in the same directory. Sourced before .zshrc, so the
# hooks move themselves back to first and last when themes add theirs.

typeset -g __rediterm_prompt_start=$'%{\e]133;A\a%}'
typeset -g __rediterm_prompt_end=$'%{\e]133;B\a%}'

# file:// URI of $PWD; bytes outside the unreserved set are percent-encoded.
__rediterm_report_directory() {
    emulate -L zsh
    setopt no_multibyte
    local dir=$PWD encoded= char
    local -i i
    if [[ $dir == *[^-/._~A-Za-z0-9]* ]]; then
        for (( i = 1; i <= $#dir; i++ )); do
            char=$dir[i]
            if [[ $char == [-/._~A-Za-z0-9] ]]; then
                encoded+=$char
            else
                builtin printf -v char '%%%02X' "'$char"
                encoded+=$char
            fi
        done
        dir=$encoded
    fi
    builtin print -rn -- $'\e]7;file://'$HOST$dir$'\a'
}

# First precmd hook: the finished command's status, then the directory.
# Hooks share $?, so each returns the status it found.
__rediterm_precmd() {
    local ret=$?
    builtin print -rn -- $'\e]133;D;'$ret$'\a'
    __rediterm_report_directory
    return $ret
}

# Last precmd hook, after themes rebuild PS1: wrap it in prompt markers again.
__rediterm_prompt() {
    local ret=$?
    if [[ -o prompt_percent && $PS1 != *"$__rediterm_prompt_start"* ]]; then
        PS1=$__rediterm_prompt_start$PS1$__rediterm_prompt_end
    fi
    if [[ ${precmd_functions[1]} != __rediterm_precmd || ${precmd_functions[-1]} != __rediterm_prompt ]]; then
        precmd_functions=(__rediterm_precmd ${precmd_functions:#__rediterm_(precmd|prompt)} __rediterm_prompt)
    fi
    if [[ ${preexec_functions[-1]} != __rediterm_preexec ]]; then
        preexec_functions=(${preexec_functions:#__rediterm_preexec} __rediterm_preexec)
    fi
    return $ret
}

# Last preexec hook: command output starts here.
__rediterm_preexec() {
    builtin print -rn -- $'\e]133;C\a'
}

typeset -ga precmd_functions preexec_functions
precmd_functions=(__rediterm_precmd $precmd_functions __rediterm_prompt)
preexec_functions+=(__rediterm_preexec)
