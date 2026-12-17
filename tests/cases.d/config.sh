# shellcheck shell=bash disable=SC2016
t config.repo-bad exact 'git init -q && printf "[broken\\n" >>.git/config && $G hash-object -w --stdin </dev/null'
t config.repo-continuation exact 'git init -q --object-format=sha256 && printf "[Extensions] objectFormat = sha\\\\\\n256\\n" >>.git/config && $G hash-object -w --stdin </dev/null'

config_sample() {
	printf "\357\273\277" >cfg
	cat >>cfg <<\END
[SEC.Sub] flag
  empty =  ; comment
  label = " #; \" \\ \b\n\t " # tail
[sec "Sub"]
  Label = Hello \
there
  label = blue12
[sec "a\"b\\c\q"]
  x-y2 = abc
END
}
t config.syntax exact 'config_sample && $G config --file=cfg --list'
t config.list-null exact 'config_sample && $G config -f cfg -zl --show-scope --show-origin'
t config.name-only exact 'config_sample && $G config -f cfg --name-only --list'
t config.last exact 'config_sample && $G config -f cfg --get SEC.Sub.Label'
t config.all exact 'config_sample && $G config -f cfg --get-all sec.Sub.label "!^blue"'
t config.regexp exact 'config_sample && $G config -f cfg --get-regexp "^SEC\.Sub\.(FLAG|LABEL)$" "^[a-z]+[0-9]+$"'
t config.regexp-null exact 'config_sample && $G config -f cfg -z --get-regexp "^sec\."'
t config.regexp-names exact 'config_sample && $G config -f cfg --name-only --get-regexp "^sec\.sub\."'
t config.invalid-pattern exact '$G config --get-regexp "["'
t config.invalid-value-pattern exact '$G config --get sec.key "["'
t config.missing exact 'git init -q && $G config --local --get foo.bar'
t config.bad-key exact '$G config foo.3bar'
t config.bad-section exact '$G config foo'
t config.bad-subsection exact 'printf "[s \"sub]\n" >cfg && $G config -f cfg -l'
t config.bad-escape exact 'printf "%s\n" "[s]" "x=ok" "b=bad\q" >cfg && $G config -f cfg -l'
t config.bad-key-line exact 'printf "[s]\na=ok\ninvalid_key=x\n" >cfg && $G config -f cfg s.a'
t config.bad-continuation exact 'printf "%s\n" "[s]" "x=one\\" "two\p" >cfg && $G config -f cfg s.x'
t config.stdin exact 'config_sample && $G config -f - --show-origin -l <cfg'
t config.no-file exact '$G config -f missing -l'
t config.default exact '$G config --show-origin --show-scope --type=int --default 2k foo.bar'
t config.boolean exact 'printf "[a]\nb\nb=\nb=yes\nb=OFF\nb=1\nb=0\nb=-2\n" >cfg && $G config -f cfg --bool --get-all a.b'
t config.bool-or-int exact 'printf "[a]\nb\nb=\nb=ON\nb=1\nb=-2k\n" >cfg && $G config -f cfg --type=bool-or-int --get-all a.b'
t config.int exact 'printf "[a]\nb=2G\nb=1m\nb=-2K\nb=0x20\nb=010\n" >cfg && $G config -f cfg --int --get-all a.b'
t config.overflow exact 'printf "[a]b=9223372036854775807k\n" >cfg && $G config -f cfg --int a.b'
t config.invalid-int exact 'printf "[a]b=xyz\n" >cfg && $G config -f cfg --int a.b'
t config.invalid-bool exact 'printf "[a]b=maybe\n" >cfg && $G config -f cfg --type=bool a.b'
t config.path exact 'printf "[a]b=~/abc\n" >cfg && $G config -f cfg --type=path a.b'
t config.local-outside exact '$G config --local -l'
t config.local-subdir exact 'git init -q && mkdir sub && cd sub && $G config --local -l --show-origin --show-scope'
t config.scopes exact '
	git init -q && unset GIT_CONFIG_GLOBAL && export HOME=$PWD XDG_CONFIG_HOME=$PWD/xdg &&
	mkdir -p xdg/git && printf "[s]k=xdg\n" >xdg/git/config && printf "[s]k=home\n" >.gitconfig &&
	git config s.k local && $G config --show-origin --show-scope --get-all s.k && $G config --global s.k && $G config s.k'
t config.overrides exact '
	export GIT_CONFIG_GLOBAL=global GIT_CONFIG_SYSTEM=system GIT_CONFIG_NOSYSTEM=false &&
	printf "[s]k=global\n" >global && printf "[s]k=system\n" >system &&
	GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=s.k GIT_CONFIG_VALUE_0=env $G config -l --show-scope --show-origin'
t config.includes exact '
	export HOME=$PWD && git init -q && printf "[s]k=first\n[include]path=more\n[s]k=last\n" >>.git/config &&
	printf "[s]k=second\n[include]path=~/extra\n" >.git/more && printf "[s]k=third\n" >extra &&
	$G config --show-origin --show-scope --get-all s.k && $G config --local --get-all s.k &&
	$G config --includes --file .git/config --get-all s.k'
t config.cycle exact 'printf "[include]path=cfg\n" >cfg && $G config --includes -f cfg -l'
