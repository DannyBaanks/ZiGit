# shellcheck shell=bash disable=SC2016
# A `.git` file (`gitdir: <path>`, as in submodules and --separate-git-dir) names the repository.
t gitfile.separate exact 'git init -q --separate-git-dir=store wt && cd wt && echo a >a && git add a &&
	$G config x.y z && git config -f ../store/config x.y && $G rev-parse --git-dir --show-toplevel --is-inside-work-tree &&
	$G rev-parse :a && $G ls-files -s && $G config --show-origin --get x.y'
t gitfile.relative exact 'git init -q --bare -q mod.git && git -C mod.git config core.worktree ../w && git -C mod.git config core.bare false &&
	mkdir -p w/d && echo "gitdir: ../mod.git" >w/.git && cd w/d && $G config a.b c && git -C ../../mod.git config a.b &&
	$G rev-parse --show-toplevel --show-prefix --git-dir --is-bare-repository'
t gitfile.broken exit 'mkdir w && echo "gitdir: ../nowhere" >w/.git && cd w && $G rev-parse --git-dir'
t gitfile.index-subdir exact 'git init -q --separate-git-dir=store wt && mkdir wt/d && echo x >wt/d/f && echo y >wt/top &&
	cd wt/d && $G update-index --add f ../top && $G ls-files -s && $G ls-files --full-name && $G write-tree'
