#!/usr/bin/env zsh

# Default key binding
(( ! ${+ZSH_COPILOT_KEY} )) &&
    typeset -g ZSH_COPILOT_KEY='^z'

# Configuration options
(( ! ${+ZSH_COPILOT_SEND_CONTEXT} )) &&
    typeset -g ZSH_COPILOT_SEND_CONTEXT=true

(( ! ${+ZSH_COPILOT_DEBUG} )) &&
    typeset -g ZSH_COPILOT_DEBUG=false

# Recent-history context: capture executed commands + their exit codes so the
# AI can suggest fixes for commands that just failed.
(( ! ${+ZSH_COPILOT_INCLUDE_HISTORY} )) &&
    typeset -g ZSH_COPILOT_INCLUDE_HISTORY=true

(( ! ${+ZSH_COPILOT_HISTORY_SIZE} )) &&
    typeset -gi ZSH_COPILOT_HISTORY_SIZE=10

(( ! ${+ZSH_COPILOT_HISTORY_FILE} )) &&
    typeset -g ZSH_COPILOT_HISTORY_FILE="${TMPDIR:-/tmp}/zsh-copilot-history-${UID}"

if [[ "$ZSH_COPILOT_INCLUDE_HISTORY" == 'true' ]]; then
    _zsh_copilot_record_history() {
        local last_exit=$?
        local last_cmd
        last_cmd=$(fc -ln -1 2>/dev/null | sed 's/^[[:space:]]*//')
        [[ -z "$last_cmd" ]] && return
        # Strip tabs/newlines from the command so each record stays on one line
        last_cmd=${last_cmd//$'\t'/ }
        last_cmd=${last_cmd//$'\n'/ }
        printf '%s\t%d\n' "$last_cmd" "$last_exit" >> "$ZSH_COPILOT_HISTORY_FILE"
        # Trim to the last N entries
        if [[ -f "$ZSH_COPILOT_HISTORY_FILE" ]]; then
            tail -n "$ZSH_COPILOT_HISTORY_SIZE" "$ZSH_COPILOT_HISTORY_FILE" \
                > "${ZSH_COPILOT_HISTORY_FILE}.tmp" \
                && mv "${ZSH_COPILOT_HISTORY_FILE}.tmp" "$ZSH_COPILOT_HISTORY_FILE"
        fi
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd _zsh_copilot_record_history
fi

# New option to select AI provider
if [[ -z "$ZSH_COPILOT_AI_PROVIDER" ]]; then
    if [[ -n "$OPENAI_API_KEY" ]]; then
        typeset -g ZSH_COPILOT_AI_PROVIDER="openai"
    elif [[ -n "$ANTHROPIC_API_KEY" ]]; then
        typeset -g ZSH_COPILOT_AI_PROVIDER="anthropic"
    else
        echo "No AI provider selected. Please set ZSH_COPILOT_AI_PROVIDER=ollama, OPENAI_API_KEY, or ANTHROPIC_API_KEY."
        return 1
    fi
fi

# System prompt
if [[ -z "$ZSH_COPILOT_SYSTEM_PROMPT" ]]; then
read -r -d '' ZSH_COPILOT_SYSTEM_PROMPT <<- EOM
  You will be given the raw input of a shell command. 
  Your task is to either complete the command or provide a new command that you think the user is trying to type. 
  If you return a completely new command for the user, prefix is with an equal sign (=). 
  If you return a completion for the user's command, prefix it with a plus sign (+). 
  MAKE SURE TO ONLY INCLUDE THE REST OF THE COMPLETION!!! 
  Do not write any leading or trailing characters except if required for the completion to work. 

  Only respond with either a completion or a new command, not both. 
  Your response may only start with either a plus sign or an equal sign.
  Your response MAY NOT start with both! This means that your response IS NOT ALLOWED to start with '+=' or '=+'.

  Your response MAY NOT contain any newlines!
  Do NOT add any additional text, comments, or explanations to your response.
  Do not ask for more information, you won't receive it. 

  Your response will be run in the user's shell.
  The users shell name and version is provided in the Context block (e.g. like 'Shell: zsh 5.9'). Generated commands MUST be valid syntax for THAT shell and respect its quoting, word-splitting, globbing and expansion rules. Do not emit bash-only or fish-only syntax when the user is in zsh, and vice versa. When in doubt, prefer POSIX-compatible syntax.
  Make sure input is escaped correctly if needed so.
  Your input should be able to run without any modifications to it.
  DO NOT INTERACT WITH THE USER IN NATURAL LANGUAGE! If you do, you will be banned from the system. 
  Note that the double quote sign is escaped. Keep this in mind when you create quotes. 
  Here are two examples:
    * User input: 'list files in current directory'; Your response: '=ls' (ls is the builtin command for listing files)
    * User input: 'cd /tm'; Your response: '+p' (/tmp is the standard temp folder on linux and mac).

  You may also be given a Recent shell history block listing the user's last commands as 'command<TAB>exit_code' (one per line, most recent last; exit code 0 = success, non-zero = failure). Use this to detect typos or mistakes and suggest fixes. If the user input is empty AND the most recent command has a non-zero exit code, treat the request as 'fix the last command' and respond with '=<corrected command>'. Never reference history in natural language; still respond ONLY with '=...' or '+...'.
EOM
fi

if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
    touch /tmp/zsh-copilot.log
fi

function _fetch_suggestions() {
    local data
    local response
    local message

    if [[ "$ZSH_COPILOT_AI_PROVIDER" == "openai" ]]; then
        # OpenAI's API payload (built via jq so arbitrary content is JSON-safe)
        data=$(jq -n --arg sys "$full_prompt" --arg usr "$input" '{
            model: "gpt-4o-mini",
            messages: [
                {role: "system", content: $sys},
                {role: "user", content: $usr}
            ]
        }')
        response=$(curl "https://${openai_api_url}/v1/chat/completions" \
            --silent \
            -H "Content-Type: application/json" \
            -H "Authorization: Bearer $OPENAI_API_KEY" \
            -d "$data")
        response_code=$?

        if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
            echo "{\"date\":\"$(date)\",\"log\":\"Called OpenAI API\",\"input\":\"$input\",\"response\":\"$response\",\"response_code\":\"$response_code\"}" >> /tmp/zsh-copilot.log
        fi

        if [[ $response_code -ne 0 ]]; then
            echo "Error fetching suggestions from the OpenAI API. Please check your API key and try again." > /tmp/.zsh_copilot_error
            return 1
        fi

        message=$(echo "$response" | tr -d '\n' | jq -r '.choices[0].message.content')
    elif [[ "$ZSH_COPILOT_AI_PROVIDER" == "anthropic" ]]; then
        # Anthropic's API payload (built via jq so arbitrary content is JSON-safe)
        data=$(jq -n --arg sys "$full_prompt" --arg usr "$input" '{
            model: "claude-3-5-sonnet-latest",
            max_tokens: 1000,
            system: $sys,
            messages: [
                {role: "user", content: $usr}
            ]
        }')
        response=$(curl "https://${anthropic_api_url}/v1/messages" \
            --silent \
            -H "Content-Type: application/json" \
            -H "x-api-key: $ANTHROPIC_API_KEY" \
            -H "anthropic-version: 2023-06-01" \
            -d "$data")
        response_code=$?

        if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
            echo "{\"date\":\"$(date)\",\"log\":\"Called Anthropic API\",\"input\":\"$input\",\"response\":\"$response\",\"response_code\":\"$response_code\"}" >> /tmp/zsh-copilot.log
        fi

        if [[ $response_code -ne 0 ]] || [[ $(echo "$response" | jq -r '.type') == 'error' ]]; then
            if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
                echo "{\"date\":\"$(date)\",\"log\":\"Error fetching Anthropic\"}" >> /tmp/zsh-copilot.log
            fi

            echo "Error fetching suggestions from the Anthropic API. Please check your API key and try again." > /tmp/.zsh_copilot_error
            return 1
        fi

        message=$(echo "$response" | tr -d '\n' | jq -r '.content[0].text')
    elif [[ "$ZSH_COPILOT_AI_PROVIDER" == "ollama" ]]; then
        # Ollama's API payload (chat endpoint, built via jq so arbitrary content is JSON-safe).
        # 'think: false' suppresses the verbose <think>...</think> block that
        # reasoning-capable models (gemma4, qwen-r1, etc.) emit by default --
        # we only want the final command, not the chain-of-thought. Ollama
        # ignores the option for non-reasoning models.
        data=$(jq -n \
            --arg model "${ZSH_COPILOT_OLLAMA_MODEL:-llama3.2}" \
            --arg sys "$full_prompt" \
            --arg usr "$input" '{
            model: $model,
            stream: false,
            think: false,
            messages: [
                {role: "system", content: $sys},
                {role: "user", content: $usr}
            ]
        }')
        response=$(curl "${ollama_api_url}/api/chat" \
            --silent \
            -H "Content-Type: application/json" \
            -d "$data")
        response_code=$?

        if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
            echo "{\"date\":\"$(date)\",\"log\":\"Called Ollama API\",\"input\":\"$input\",\"response\":\"$response\",\"response_code\":\"$response_code\"}" >> /tmp/zsh-copilot.log
        fi

        if [[ $response_code -ne 0 ]] \
            || [[ -n $(echo "$response" | jq -r '.error // empty' 2>/dev/null) ]]; then
            if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
                echo "{\"date\":\"$(date)\",\"log\":\"Error fetching Ollama\",\"response\":$(printf '%s' "$response" | jq -Rs . 2>/dev/null || echo '\"<unprintable>\"')}" >> /tmp/zsh-copilot.log
            fi

            echo "Error fetching suggestions from the Ollama API. Please ensure Ollama is running and the model is pulled." > /tmp/.zsh_copilot_error
            return 1
        fi

        message=$(printf '%s' "$response" | jq -r '.message.content' 2>/dev/null)
        if [[ -z "$message" ]]; then
            # Response was 200 but jq could not extract .message.content. The
            # most common cause is a malformed JSON body from the model (e.g.
            # unescaped control chars sneaking through). Capture the raw bytes
            # so the user can inspect what happened.
            local dump="${TMPDIR:-/tmp}/zsh-copilot-bad-response.json"
            printf '%s' "$response" > "$dump"
            if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
                echo "{\"date\":\"$(date)\",\"log\":\"Ollama returned unparseable body, dumped to $dump\"}" >> /tmp/zsh-copilot.log
            fi
            echo "Ollama returned a response zsh-copilot could not parse. Raw body saved to $dump." > /tmp/.zsh_copilot_error
            return 1
        fi
    else
        echo "Invalid AI provider selected. Please choose 'openai', 'anthropic', or 'ollama'."
        return 1
    fi

    echo "$message" > /tmp/zsh_copilot_suggestion || return 1
}


function _show_loading_animation() {
    local pid=$1
    local interval=0.1
    local animation_chars=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
    local i=1

    cleanup() {
      kill $pid
      echo -ne "\e[?25h"
    }
    trap cleanup SIGINT
    
    while kill -0 $pid 2>/dev/null; do
        # Display current animation frame
        zle -R "${animation_chars[i]}"

        # Update index, make sure it starts at 1
        i=$(( (i + 1) % ${#animation_chars[@]} ))

        if [[ $i -eq 0 ]]; then
            i=1
        fi
        
        sleep $interval
    done

    echo -ne "\e[?25h"
    trap - SIGINT
}

function _suggest_ai() {
    #### Prepare environment
    local openai_api_url=${OPENAI_API_URL:-"api.openai.com"}
    local anthropic_api_url=${ANTHROPIC_API_URL:-"api.anthropic.com"}
    local ollama_api_url=${OLLAMA_API_URL:-"http://localhost:11434"}

    local context_info=""
    if [[ "$ZSH_COPILOT_SEND_CONTEXT" == 'true' ]]; then
        local system shell_name shell_version

        if [[ "$OSTYPE" == "darwin"* ]]; then
            system="Your system is ${$(sw_vers | xargs | sed 's/ /./g')}."
        else
            system="Your system is ${$(cat /etc/*-release | xargs | sed 's/ /,/g')}."
        fi

        # Best-effort detection of the actual interactive shell + version,
        # so the AI can target its syntax (zsh vs bash vs fish, etc.).
        if [[ -n "$ZSH_VERSION" ]]; then
            shell_name="zsh"; shell_version="$ZSH_VERSION"
        elif [[ -n "$BASH_VERSION" ]]; then
            shell_name="bash"; shell_version="$BASH_VERSION"
        else
            shell_name="${SHELL:t}"; shell_version="unknown"
        fi

        context_info="Context: You are user $(whoami) with id $(id) in directory $(pwd).
            Shell: ${shell_name} ${shell_version} (\$SHELL=$SHELL). Generated commands must be valid syntax for this exact shell.
            Your terminal is $(echo $TERM) running on $(uname -a).
            $system"
    fi

    local history_context=""
    if [[ "$ZSH_COPILOT_INCLUDE_HISTORY" == 'true' ]] \
        && [[ -s "$ZSH_COPILOT_HISTORY_FILE" ]]; then
        # jq handles JSON-escaping of the full prompt, so we can just inline
        # the file contents verbatim (newlines/tabs/quotes are all fine).
        history_context=$'\nRecent shell history (command<TAB>exit_code, most recent last):\n'"$(<"$ZSH_COPILOT_HISTORY_FILE")"
    fi

    ##### Get input
    rm -f /tmp/zsh_copilot_suggestion
    local input="${BUFFER:0:$CURSOR}"

    _zsh_autosuggest_clear

    local full_prompt="$ZSH_COPILOT_SYSTEM_PROMPT $context_info $history_context"

    ##### Fetch message
    read < <(_fetch_suggestions & echo $!)
    local pid=$REPLY

    _show_loading_animation $pid
    local response_code=$?

    if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
        echo "{\"date\":\"$(date)\",\"log\":\"Fetched message\",\"input\":\"$input\",\"response\":\"$response_code\",\"message\":\"$message\"}" >> /tmp/zsh-copilot.log
    fi

    if [[ ! -f /tmp/zsh_copilot_suggestion ]]; then
        _zsh_autosuggest_clear
        echo $(cat /tmp/.zsh_copilot_error 2>/dev/null || echo "No suggestion available at this time. Please try again later.")
        return 1
    fi

    local message=$(cat /tmp/zsh_copilot_suggestion)

    ##### Process response

    # Defensive sanitisation: small / less-instruction-following models
    # sometimes wrap the response in code fences, prepend whitespace, or sneak
    # in newlines despite the system prompt forbidding them. Without this the
    # garbage is pushed straight into the buffer and visually collides with
    # the prompt and any leftover spinner artifacts.
    message=${message#"${message%%[![:space:]]*}"}   # strip leading whitespace
    message=${message%"${message##*[![:space:]]}"}   # strip trailing whitespace
    message=${message//$'\r'/}                       # drop carriage returns
    # Strip a leading ```lang fence if present, plus a trailing ``` fence
    if [[ "$message" == '```'* ]]; then
        message=${message#\`\`\`*$'\n'}
        message=${message%$'\n'\`\`\`}
        message=${message%\`\`\`}
    fi

    local first_char=${message:0:1}
    local suggestion=${message:1:${#message}}
    # The protocol forbids newlines in the suggestion itself; collapse any
    # the model emitted into single spaces so they can't trigger an
    # accidental "Enter" when zle -U pushes them into the input stream.
    suggestion=${suggestion//$'\n'/ }

    if [[ "$ZSH_COPILOT_DEBUG" == 'true' ]]; then
        echo "{\"date\":\"$(date)\",\"log\":\"Suggestion extracted.\",\"input\":\"$input\",\"response\":\"$response\",\"first_char\":\"$first_char\",\"suggestion\":\"$suggestion\",\"data\":\"$data\"}" >> /tmp/zsh-copilot.log
    fi

    ##### And now, let's actually show the suggestion to the user!

    # Clear the spinner status line and force a clean redraw before we
    # mutate the buffer, otherwise the spinner can overlap the new prompt.
    _zsh_autosuggest_clear
    zle reset-prompt

    if [[ "$first_char" == '=' ]]; then
        # Reset user input
        BUFFER=""
        CURSOR=0

        zle -U "$suggestion"
    elif [[ "$first_char" == '+' ]]; then
        _zsh_autosuggest_suggest "$suggestion"
    fi
}

function zsh-copilot() {
    echo "ZSH Copilot is now active. Press $ZSH_COPILOT_KEY to get suggestions."
    echo ""
    echo "Configurations:"
    echo "    - ZSH_COPILOT_KEY: Key to press to get suggestions (default: ^z, value: $ZSH_COPILOT_KEY)."
    echo "    - ZSH_COPILOT_SEND_CONTEXT: If \`true\`, zsh-copilot will send context information (whoami, shell, pwd, etc.) to the AI model (default: true, value: $ZSH_COPILOT_SEND_CONTEXT)."
    echo "    - ZSH_COPILOT_AI_PROVIDER: AI provider to use ('openai', 'anthropic', or 'ollama', value: $ZSH_COPILOT_AI_PROVIDER)."
    echo "    - ZSH_COPILOT_OLLAMA_MODEL: Ollama model to use when provider is 'ollama' (default: llama3.2, value: $ZSH_COPILOT_OLLAMA_MODEL)."
    echo "    - OLLAMA_API_URL: Ollama base URL incl. scheme (default: http://localhost:11434, value: $OLLAMA_API_URL)."
    echo "    - ZSH_COPILOT_INCLUDE_HISTORY: If \`true\`, append the last N executed commands and their exit codes to the prompt so the AI can fix failed commands (default: true, value: $ZSH_COPILOT_INCLUDE_HISTORY)."
    echo "    - ZSH_COPILOT_HISTORY_SIZE: How many recent commands to include in the history context (default: 10, value: $ZSH_COPILOT_HISTORY_SIZE)."
    echo "    - ZSH_COPILOT_HISTORY_FILE: Path to the rolling history file (default: \$TMPDIR/zsh-copilot-history-\$UID, value: $ZSH_COPILOT_HISTORY_FILE)."
    echo "    - ZSH_COPILOT_SYSTEM_PROMPT: System prompt to use for the AI model (uses a built-in prompt by default)."
}

zle -N _suggest_ai
bindkey "$ZSH_COPILOT_KEY" _suggest_ai

