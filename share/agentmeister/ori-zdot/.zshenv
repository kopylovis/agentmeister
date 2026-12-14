# agentmeister guard для Ori Code. Ori выполняет команды через zsh -l -c, и zsh до самой команды читает этот файл
# (ZDOTDIR ставит agentmeister --harness ori серверу Ori). Текст команды лежит в ZSH_EXECUTION_STRING: опасную
# guard отклоняет, и команда не выполняется. Затем ZDOTDIR возвращается к прежнему, чтобы .zshenv, .zprofile
# и .zlogin пользователя работали как всегда.
if [[ -n ${AGENTMEISTER_ORI_ZDOTDIR+x} ]]; then
  if [[ -n $AGENTMEISTER_ORI_ZDOTDIR ]]; then ZDOTDIR=$AGENTMEISTER_ORI_ZDOTDIR; else unset ZDOTDIR; fi
fi
if [[ -n $ZSH_EXECUTION_STRING && -n $AGENTMEISTER_ORI_GUARD ]]; then
  /usr/bin/python3 -I -B "$AGENTMEISTER_ORI_GUARD" ori-guard "$PWD" "$ZSH_EXECUTION_STRING" || exit 126
fi
if [[ -r ${ZDOTDIR:-$HOME}/.zshenv ]]; then
  source "${ZDOTDIR:-$HOME}/.zshenv"
fi
