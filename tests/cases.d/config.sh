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

t config.set exact 'git init -q && $G config MySection.MyKey "value" && $G config mySECTION.myKEY " another "'
t config.new-subsection exact 'git init -q && $G config "branch.A.b\"\\C.remote" "foo" && $G config "branch.a.b\"\\C.remote" "bar"'
t config.add exact 'git init -q && $G config --add core.a first && $G config --add CORE.a second && $G config --get-all core.a'
t config.quoting exact '
	for v in "" " a" "b " "a;b" "#x" "a\"b" "a\b" "$(printf "a\tb\nc")"; do
		$G config -f cfg --add s.K "$v" || exit
	done && cat cfg && $G config -f cfg --get-all s.k'
t config.section-order exact '
	printf "[x]\nk = first\n# keep\n[y]\nkey=yes\n[X]\nz = end\n# comment\n[z]\n" >cfg &&
	$G config -f cfg x.new val && cat cfg && $G config -f cfg --add x.k more && cat cfg'
t config.replace exact '
	printf "[x]\na=one\nb=keep\na=two\n[y]\n[x]\na=three\n" >cfg &&
	$G config -f cfg --replace-all X.A new "^(one|three)$" && cat cfg'
t config.replace-inline exact '
	printf "[x]a=one\nb=keep\n[x]\na=two\n" >cfg && $G config -f cfg --replace-all x.a new && cat cfg'
t config.set-pattern exact 'git init -q && git config x.a one && $G config x.a two "^other$" && $G config x.a three "!one"'
t config.unset-pattern exact 'git init -q && git config x.a one && git config --add x.a two && $G config --unset x.a "^o.*"'
t config.fixed exact 'git init -q && git config x.a a.b && git config --add x.a axb && $G config --fixed-value --unset x.a a.b'
t config.unset-missing exact 'git init -q && $G config --unset x.unknown'
t config.unset-duplicate exact 'git init -q && git config x.a one && git config --add x.a two && $G config --unset x.a'
t config.set-duplicate exact 'git init -q && git config x.a one && git config --add x.a two && $G config X.A three'
t config.unset-all exact '
	printf "[x]\na=one\n[x] a=two\n[y]\nb=remain\n[x]\na=three" >cfg &&
	$G config -f cfg --unset-all x.a && cat cfg'
t config.unset-comment exact 'printf "[x]\n# preserve\na=1\n[y]\n" >cfg && $G config -f cfg --unset x.a && cat cfg'
t config.unset-continuation exact 'printf "%s\n" "[s]" "before=yes" "x=one\\" "two" "after=yes" >cfg && $G config -f cfg --unset s.x && cat cfg'
t config.rename exact '
	printf "[x.a]\nb=c\n[x \"a\"] k=v\n[z]\n" >cfg &&
	$G config -f cfg --rename-section x.a "new.sub section" && cat cfg'
t config.remove exact 'git init -q && git config x.a abc && git config y.b cde && $G config --remove-section x'
t config.no-section exact 'git init -q && $G config --rename-section x y'
t config.bad-write exact 'git init -q && $G config missing v'
t config.bad-variable exact 'git init -q && $G config x.1bad v'
t config.write-malformed exact 'printf "[x]\na=bad\\\q\n" >cfg && $G config -f cfg x.a value; rc=$?; cat cfg; test ! -e cfg.lock || exit 55; exit "$rc"'
t config.typed-write exact 'git init -q && $G config --bool x.flag YES && $G config --type=int x.num -2m && $G config --bool-or-int x.other 1 && $G config --path x.dir "~/test"'
t config.typed-write-invalid exact 'git init -q && $G config --int x.num 1q'
t config.lock exact 'git init -q && echo busy >.git/config.lock && $G config x.a b; rc=$?; cat .git/config.lock; exit "$rc"'
t config.global-write exact 'export GIT_CONFIG_GLOBAL=$PWD/gitconfig && $G config --global x.y v && cat gitconfig'
t config.xdg-write exact 'unset GIT_CONFIG_GLOBAL && export HOME=$PWD && mkdir -p .config/git && touch .config/git/config && $G config --global x.y v && cat .config/git/config'
t config.symlink exact 'ln -s target cfg && $G config -f cfg x.y v && test -L cfg && cat target'
t config.counted-pattern exact 'printf "[x]\ny=a\ny=aa\ny=aaa\ny=abab\n" >cfg && $G config -f cfg --get-all x.y "^(a{2,3}|(ab){2,})$"'
t config.bad-count exact '$G config --get-regexp "x{3,2}"'
t config.bare-origin exact 'git init -q --bare repo.git && cd repo.git && $G config --local --show-origin -l'
t config.empty-header-comment exact 'printf "[s] # preserve\n[next]\n" >cfg && $G config -f cfg s.a v && cat cfg'
t config.missing-include-value exact 'printf "[include]\npath\n" >cfg && $G config -f cfg --includes -l'
t config.env-filter exact 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=x.y GIT_CONFIG_VALUE_0=one $G config --get-all x.y "^two"'
t config.malformed-global exact 'printf "[broken\n" >global && GIT_CONFIG_GLOBAL=global $G config --list'
t config.worktree exact 'git init -q && git config core.repositoryformatversion 1 && git config extensions.worktreeconfig true &&
	$G config --worktree foo.bar abc && cat .git/config.worktree && $G config --show-origin --show-scope --get foo.bar'
t config.origin-write exit 'git init -q && $G config --show-origin x.y no'
