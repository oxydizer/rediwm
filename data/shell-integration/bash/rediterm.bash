# RediTerm shell integration for Bash. RediTerm starts interactive Bash with
# --rcfile pointing here, so this file reads ~/.bashrc in its place and then
# marks prompts and commands (OSC 133) and reports the working directory
# (OSC 7): prompt jumps, finished-command notices and new tabs in the same
# directory use them. REDITERM_SHELL_INTEGRATION=0 starts Bash without it.

if [[ -r ~/.bashrc ]]; then
    builtin source ~/.bashrc
fi

# PS0 and ${var@a} need Bash 4.4.
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    __rediterm_prompt_start='\[\e]133;A\a\]'
    __rediterm_prompt_end='\[\e]133;B\a\]'
    __rediterm_output_start='\e]133;C\a'

    # file:// URI of $PWD; bytes outside the unreserved set are percent-encoded.
    __rediterm_report_directory() {
        local path=$PWD
        if [[ $path == *[!-/._~A-Za-z0-9]* ]]; then
            local LC_ALL=C encoded= char i
            for (( i = 0; i < ${#path}; i++ )); do
                char=${path:i:1}
                case $char in
                    [-/._~A-Za-z0-9]) encoded+=$char ;;
                    *) builtin printf -v char '%%%02X' "'$char"; encoded+=$char ;;
                esac
            done
            path=$encoded
        fi
        builtin printf '\e]7;file://%s%s\a' "${HOSTNAME-}" "$path"
    }

    # First in PROMPT_COMMAND: the finished command's status, then the
    # directory. Returning the status keeps $? for the user's own hooks.
    __rediterm_precmd() {
        local status=$?
        builtin printf '\e]133;D;%s\a' "$status"
        __rediterm_report_directory
        return "$status"
    }

    # Last in PROMPT_COMMAND, after themes rebuild PS1: wrap it in prompt
    # markers again, and end PS0 with the output marker.
    __rediterm_prompt() {
        local status=$?
        [[ $PS1 == *"$__rediterm_prompt_start"* ]] || PS1=$__rediterm_prompt_start$PS1$__rediterm_prompt_end
        [[ ${PS0-} == *"$__rediterm_output_start"* ]] || PS0=${PS0-}$__rediterm_output_start
        return "$status"
    }

    if [[ -v PROMPT_COMMAND && ${PROMPT_COMMAND@a} == *a* ]]; then
        PROMPT_COMMAND=(__rediterm_precmd "${PROMPT_COMMAND[@]}" __rediterm_prompt)
    else
        PROMPT_COMMAND=$'__rediterm_precmd\n'${PROMPT_COMMAND-}$'\n__rediterm_prompt'
    fi
fi
