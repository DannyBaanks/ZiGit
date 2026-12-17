# shellcheck shell=bash disable=SC2016
t config.repo-bad exact 'git init -q && printf "[broken\\n" >>.git/config && $G hash-object -w --stdin </dev/null'
t config.repo-continuation exact 'git init -q --object-format=sha256 && printf "[Extensions] objectFormat = sha\\\\\\n256\\n" >>.git/config && $G hash-object -w --stdin </dev/null'
