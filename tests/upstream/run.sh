#!/usr/bin/env bash
# Run Git v2.43.0's unmodified tests against ZiGit.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
zigit=$(realpath "${1:-$root/zig-out/bin/zigit}")
src=$(cd "${2:-$HOME/.cache/zigit-upstream/git-2.43.0}" && pwd -P)
if [[ $# -gt 2 || ! -f $zigit || ! -x $zigit || ! -x $src/t/helper/test-tool ||
      $("$src/git" --version) != "git version 2.43.0" ]]; then
    echo "Usage: $0 [zigit-binary] [built-git-2.43.0-directory]" >&2
    exit 2
fi

skips=$(awk '
    /^[[:space:]]*(#|$)/ { next }
    # "tNNNN.M?" marks a skip that depends on the host (a test prerequisite
    # such as AUTOIDENT): accepted when it happens, not forced, not required.
    { key = $1; optional = sub(/\?$/, "", key) }
    key !~ /^(t7003|t009[12]|t0201|t3040|t5400|t7610|t7800|t6060|t9002|t5150|t5571|t1800|t750[34]|t4203|t7510|t7030|t7031|t7528|t5319|t5323|t7900|t0068|t74(0[01367]|1[1234679])|t7506|t4027|t5526|t030[012]|t556[02]|t5570|t570[02]|t581[0-3]|t5318|t0007|t6050|t9300|t9350|t500[0-4]|t6020|t5607|t800[123489]|t801[13]|t6030|t330[1-6]|t3202|t4301|t7513|t415[012]|t0030|t5100|t4204|t4014|t41([0123][0-9]|4[01])|t1091|t781[02]|t7001|t7300|t240[0-7]|t0003|t002[017]|t001[24]|t0034|t1305|t150[14]|t5505|t552[01]|t1450|t1410|t6500|t7700|t390[345]|t6003|t6005|t6009|t6012|t6018|t6019|t6101|t6120|t7004|t1507|t4201|t55(00|10|12|16)|t5601|t3206|t4200|t6010|t640[023]|t760[0235]|t1000|t350[158]|t340[03]|t100[367]|t1300|t140[0-3]|t1503|t1600|t210[2467]|t3006|t0001|t750[12]|t420[25]|t600[06]|t0008|t3600|t3700|t706[014]|t7508|t200[06789]|t2014|t2060|t2070|t7102|t3200|t530[0234]|t531[346]|t1050|t40(00|01|02|03|13|15|17|33|50|52)|t310[1-4]|t630[0-2]|t1500)\.[1-9][0-9]*$/ || NF < 2 || seen[key]++ {
        print FILENAME ":" FNR ": invalid or duplicate skip: " $0 > "/dev/stderr"
        exit 1
    }
    !optional { print key }
' "$here/skips.txt")

mkdir -p "$root/.zig-cache"
tmp=$(mktemp -d "$root/.zig-cache/upstream.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir bin
cat >bin/git <<'WRAPPER'
#!/bin/sh
# F10 checks global options in ZiGit too. Inspect a copy of argv.
cli_target () {
    while :; do
        case "$1" in
            -C|-c|--work-tree|--git-dir) shift 2 ;;
            --no-replace-objects|--bare|--git-dir=*|--work-tree=*|--no-pager) shift ;;
            *) break ;;
        esac
    done
    case "$SUITE:$2" in t0012*:-h|t0012*:--help) return 0 ;; esac
    case "$SUITE:$1" in
        t7610*:mergetool|t7800*:difftool|t6060*:merge-index|t6060*:merge-one-file) return 0 ;;
        t9002*:column|t5150*:request-pull) return 0 ;;
        t5571*:push) return 0 ;;
        t1800*:hook|t1800*:commit|t750[34]*:commit|t750[34]*:merge) return 0 ;;
        t4203*:check-mailmap|t4203*:log|t4203*:shortlog|t4203*:blame|t4203*:commit|t4203*:cat-file) return 0 ;;
        t7[05][123][018]*:commit|t7[05][123][018]*:merge|t70[13]*:tag|t703*:verify-tag|t75[12]*:verify-commit|t75[12]*:show|t75[12]*:log) return 0 ;;
        t1091*:sparse-checkout|t1091*:worktree|t781[02]*:grep|t7001*:mv|t7300*:clean|t240*:worktree|t2404*:config|t2407*:branch) return 0 ;;
        t030*:credential|t030*:credential-store|t030*:credential-cache|t556*:http-backend) return 0 ;;
        t5570*:daemon|t57*:daemon|t581*:daemon|t557*:clone|t557*:fetch|t557*:push|t557*:ls-remote|t57*:clone|t57*:fetch|t57*:push|t57*:ls-remote|t581*:clone|t581*:fetch|t581*:push|t581*:ls-remote) return 0 ;;
        t74*:submodule|t74*:submodule--helper|t7414*:add|t74*:clone|t7506*:status|t7506*:diff|t4027*:diff|t4027*:diff-files|t4027*:diff-index|t5526*:fetch) return 0 ;;
        t7003*:filter-branch|t0091*:bugreport|t0092*:diagnose|t0201*:sh-i18n--envsubst|t3040*:fsck|t3040*:diff*) return 0 ;;
        t5319*:multi-pack-index|t7900*:maintenance|t0068*:for-each-repo|t5323*:pack-redundant) return 0 ;;
        t5318*:commit-graph) return 0 ;;
        t0007*:var) return 0 ;;
        t6050*:replace|t6050*:cat-file|t6050*:show) return 0 ;;
        t9300*:fast-import|t9350*:fast-export|t9350*:fast-import) return 0 ;;
        t500*:archive|t500*:get-tar-commit-id|t5607*:bundle|t6020*:bundle|t5607*:clone|t6020*:clone|t5607*:fetch|t6020*:fetch|t5607*:ls-remote|t6020*:ls-remote) return 0 ;;
        t0001*:init|t0001*:aliasedinit|t0001*:script|t0012*:--list-cmds=builtins|t0012*:help|t0012*:--help|t0012*:|t0014*:nested-*|t0014*:loop-*|t0014*:frotz|t0034*:status|t1305*:config|t150[14]*:rev-parse|t5505*:remote|t552[01]*:pull) return 0 ;;
        *) return 1 ;;
    esac
}
case "$SUITE" in
    t800[123489]-*|t801[13]-*|t6030-*|t330[1-6]-*|t3202-*|t4301-*)
        hist_target () {
            while :; do
                case "$1" in
                    -C|-c|--git-dir|--work-tree) shift 2 ;;
                    --no-pager|--bare|--git-dir=*|--work-tree=*) shift ;;
                    *) break ;;
                esac
            done
            case "$SUITE:$1" in
                t80*:blame|t80*:annotate|t6030*:bisect|t33*:notes|t33*:log|t33*:show|t3202*:show-branch|t4301*:merge-tree) return 0 ;;
                *) return 1 ;;
            esac
        }
        if hist_target "$@"; then exec "$ZIGIT" "$@"; fi
        exec "$BUILT_GIT" "$@" ;;
    t7003-*|t009[12]-*|t0201-*|t3040-*|t7610-*|t7800-*|t6060-*|t9002-*|t5150-*|t5571-*|t1800-*|t750[34]-*|t4203-*|t7510-*|t703[01]-*|t7528-*|t5319-*|t7900-*|t0068-*|t5323-*|t74*-*|t7506-*|t4027-*|t5526-*|t030[012]-*|t556[02]-*|t5570-*|t570[02]-*|t581[0-3]-*|t5318-*|t0007-*|t6050-*|t9300-*|t9350-*|t500[0-4]-*|t5607-*|t6020-*|t1091-*|t781[02]-*|t7001-*|t7300-*|t240[0-7]-*|t0001-*|t001[24]-*|t0034-*|t1305-*|t150[14]-*|t5505-*|t552[01]-*)
        if cli_target "$@"; then exec "$ZIGIT" "$@"; fi
        exec "$BUILT_GIT" "$@" ;;
esac
# t1006 also uses "git -C all-two cat-file ...".
while test "$1" = -C; do
    cd "$2" || exit 1
    shift 2
done
# Transport and F5 suites build fixtures with Git and route only their commands.
case "$SUITE" in
    t7513-*|t415[012]-*|t0030-*|t5100-*|t4204-*|t4014-*|t41[0-4][0-9]-*)
        patch_target () {
            while test "$1" = -c || test "$1" = -C; do shift 2; done
            case "$SUITE:$1" in
                t7513-*:interpret-trailers|t415[012]-*:am|t0030-*:stripspace|t5100-*:mailinfo|t5100-*:mailsplit|t4204-*:patch-id|t4014-*:format-patch|t41[0-4]*:apply) return 0 ;;
            esac
            return 1
        }
        if patch_target "$@"; then exec "$ZIGIT" "$@"; fi
        exec "$BUILT_GIT" "$@" ;;
    t1006-*|t310[1-4]-*|t630[0-2]-*|t1500-*)
        if test "$1" = -c; then
            case "$3" in cat-file|ls-tree|for-each-ref|rev-parse)
                export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${2%%=*}" GIT_CONFIG_VALUE_0="${2#*=}"
                shift 2 ;;
            esac
        fi
        case "$SUITE:$1" in
            t1006-*:cat-file|t310*:ls-tree|t630*:for-each-ref|t1500-*:rev-parse) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    t0003-*|t002[017]-*)
        if test "$1" = -c; then
            export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${2%%=*}" GIT_CONFIG_VALUE_0="${2#*=}"
            shift 2
        fi
        case "$1" in
            --attr-source=*) export GIT_ATTR_SOURCE="${1#*=}"; shift ;;
            --git-dir) export GIT_DIR="$2" GIT_WORK_TREE="$4"; shift 4 ;;
        esac
        case "$SUITE" in
            t0003-*) if test "$1" = check-attr; then exec "$ZIGIT" "$@"; fi ;;
            *) case "$1" in
                hash-object|add|update-index|checkout|checkout-index|reset|diff|diff-files|diff-index|diff-tree|status) exec "$ZIGIT" "$@" ;;
            esac ;;
        esac
        exec "$BUILT_GIT" "$@" ;;
    t420[125]*|t600[03569]*|t601[289]*|t6101*|t6120*|t7004*|t1507*)
        if test "$1" = -c; then
            case "$3" in log|rev-list|rev-parse|show|describe|tag|shortlog|name-rev)
                export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${2%%=*}" GIT_CONFIG_VALUE_0="${2#*=}"
                shift 2 ;;
            esac
        fi
        case "$1" in
            log|rev-list|rev-parse|show|describe|tag|shortlog|name-rev) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    t1450-*|t1410-*|t5304-*|t6500-*|t7700-*|t390[345]-*)
        case "$1" in
            fsck|gc|repack|prune|prune-packed|count-objects|pack-refs|reflog|stash) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    t5802-*)
        case "$1" in clone|pull|daemon) exec "$ZIGIT" "$@" ;; esac
        exec "$BUILT_GIT" "$@" ;;
    t9850-*)
        case "$1" in shell|upload-pack|receive-pack|upload-archive) exec "$ZIGIT" "$@" ;; esac
        exec "$BUILT_GIT" "$@" ;;
    t5400-*)
        case "$1" in
            send-pack|push|receive-pack) exec "$ZIGIT" "$@" ;;
            -c) if test "$3" = send-pack; then exec "$ZIGIT" "$@"; fi ;;
        esac
        exec "$BUILT_GIT" "$@" ;;
    t5500-*|t5510-*|t5512-*|t5516-*|t5601-*)
        case "$1" in
            ls-remote|clone|fetch|push|fetch-pack|upload-pack|receive-pack) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    t3206-*)
        case "$1" in
            range-diff|format-patch) exec "$ZIGIT" "$@" ;;
            -c) case "$3" in range-diff|format-patch) exec "$ZIGIT" "$@" ;; esac ;;
        esac
        exec "$BUILT_GIT" "$@" ;;
    t4200-*)
        case "$1" in
            rerere|merge|-c) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    # F5 suites exercise their command with built Git for fixture setup.
    t6010*|t640[023]*|t760[0235]*|t1000*|t350[158]*|t340[03]*)
        if test "$1" = -c; then
            case "$3" in merge|cherry-pick|revert|rebase|merge-file|merge-base|read-tree)
                export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${2%%=*}" GIT_CONFIG_VALUE_0="${2#*=}"
                shift 2 ;;
            esac
        fi
        case "$SUITE:$1" in
            t6010*:merge-base|t6403*:merge-file|t1000*:read-tree|t640[02]*:merge|t760[0235]*:merge|t350*:cherry-pick|t350*:revert|t340*:rebase) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
esac
# Diff suites build their histories with Git, including unsupported
# setup operations such as read-tree --reset.
if test "${SUITE#t40}" != "$SUITE"; then
    case "$1" in
        diff|diff-tree|diff-files|diff-index) exec "$ZIGIT" "$@" ;;
        *) exec "$BUILT_GIT" "$@" ;;
    esac
fi
# Keep the previous suites' Git setup (including gitlinks and index.skipHash).
# t0008 also needs a real empty template and an embedded repo in its fixture.
case "$ZIGIT_TEST" in
    t0008-*) case "$1" in init|add) exec "$BUILT_GIT" "$@" ;; esac ;;
    t3600-*|t3700-*|t706[014]-*|t7508-*) ;;
    *) case "$1" in add|rm|status|check-ignore) exec "$BUILT_GIT" "$@" ;; esac ;;
esac
# Translate single worktree command overrides to their environment equivalents.
if test "$1" = -c; then
    case "$3" in status|rm|check-ignore)
        export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="${2%%=*}" GIT_CONFIG_VALUE_0="${2#*=}"
        shift 2 ;;
    esac
elif test "$1" = --no-optional-locks && test "$2" = status; then
    export GIT_OPTIONAL_LOCKS=0
    shift
fi
case "$1" in
    init) exec "$ZIGIT" "$@" ;;
    show-index|verify-pack|index-pack|pack-objects|unpack-objects|count-objects)
        case "$SUITE" in
            t53*|t1050*) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    branch|checkout-index|checkout|switch|restore|reset)
        case "$SUITE" in
            t200*|t2014*|t2060*|t2070*|t7102*|t3200*) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    commit|log|rev-list)
        case "$SUITE:$1" in
            t750*:commit|t420*:log|t600*:log|t600*:rev-list) exec "$ZIGIT" "$@" ;;
            *) exec "$BUILT_GIT" "$@" ;;
        esac ;;
    hash-object|cat-file|mktree|commit-tree|update-ref|symbolic-ref|check-ref-format|show-ref|rev-parse|for-each-ref|config|update-index|ls-files|read-tree|write-tree|check-ignore|add|rm|status) exec "$ZIGIT" "$@" ;;
    *) exec "$BUILT_GIT" "$@" ;;
esac
WRAPPER
# Git exposes config lookup and the active predicate only through test-tool.
cat >bin/test-tool <<'WRAPPER'
#!/bin/sh
case "$SUITE:$1" in
    t741[13]*:-C) if test "$3" = submodule; then exec "$ZIGIT" -C "$2" submodule--helper "$4" "$5"; fi ;;
    t7411*:submodule-config) shift; exec "$ZIGIT" submodule--helper config-lookup "$@" ;;
    t7411*:submodule-nested-repo-config) exec "$ZIGIT" -C "$2" submodule--helper config-list "$3" ;;
    t7411*:submodule) shift; exec "$ZIGIT" submodule--helper "$@" ;;
esac
exec "${BUILT_GIT%/*}/t/helper/test-tool" "$@"
WRAPPER
chmod +x bin/git bin/test-tool

# v2.43.0 expands $GIT_TEST_INSTALLED/git unquoted for --exec-path.
bindir=$tmp/bin
if [[ $bindir == *[[:space:]]* ]]; then
    bindir=/proc/$$/cwd/bin
fi

status=0
for script in t7610-mergetool t7800-difftool t6060-merge-index t9002-column t5150-request-pull t5571-pre-push-hook t1800-hook t7503-pre-commit-and-pre-merge-commit-hooks t7504-commit-msg-hook t4203-mailmap t7510-signed-commit t7030-verify-tag t7031-verify-tag-signed-ssh t7528-signed-commit-ssh t7003-filter-branch t0091-bugreport t0092-diagnose t0201-gettext-fallbacks t3040-subprojects-basic \
              t5319-multi-pack-index t7900-maintenance t0068-for-each-repo t5323-pack-redundant \
              t0300-credentials t0301-credential-cache t0302-credential-store t5560-http-backend-noserver t5562-http-backend-content-length \
              t5570-git-daemon t5700-protocol-v1 t5702-protocol-v2 t5810-proto-disable-local t5811-proto-disable-git t5812-proto-disable-http t5813-proto-disable-ssh \
              t7400-submodule-basic t7401-submodule-summary t7403-submodule-sync t7406-submodule-update t7407-submodule-foreach t7411-submodule-config t7412-submodule-absorbgitdirs t7413-submodule-is-active t7414-submodule-mistakes t7416-submodule-dash-url t7417-submodule-path-url t7419-submodule-set-branch t7506-status-submodule t4027-diff-submodule t5526-fetch-submodules \
              t1091-sparse-checkout-builtin t7810-grep t7812-grep-icase-non-ascii t7001-mv t7300-clean t2400-worktree-add t2401-worktree-prune t2402-worktree-list t2403-worktree-move t2404-worktree-config t2405-worktree-submodule t2406-worktree-repair t2407-worktree-heads \
              t7513-interpret-trailers t4150-am t4151-am-abort t4152-am-subjects t0030-stripspace t5100-mailinfo t4204-patch-id t4014-format-patch t4100-apply-stat t4101-apply-nonl t4102-apply-rename t4103-apply-binary t4104-apply-boundary \
              t4105-apply-fuzz t4106-apply-stdin t4107-apply-ignore-whitespace t4108-apply-threeway t4109-apply-multifrag \
              t4110-apply-scan t4111-apply-subdir t4112-apply-renames t4113-apply-ending t4114-apply-typechange \
              t4115-apply-symlink t4116-apply-reverse t4117-apply-reject t4118-apply-empty-context t4119-apply-config \
              t4120-apply-popt t4121-apply-diffs t4122-apply-symlink-inside t4123-apply-shrink t4124-apply-ws-rule \
              t4125-apply-ws-fuzz t4126-apply-empty t4127-apply-same-fn t4128-apply-root t4129-apply-samemode \
              t4130-apply-criss-cross-rename t4131-apply-fake-ancestor t4132-apply-removal t4133-apply-filenames t4135-apply-weird-filenames \
              t4136-apply-check t4138-apply-ws-expansion t4139-apply-escape t4140-apply-ita t4141-apply-too-large \
              t8001-annotate t8002-blame t8003-blame-corner-cases t8004-blame-with-conflicts t8008-blame-formats t8009-blame-vs-topicbranches t8011-blame-split-file t8013-blame-ignore-revs t6030-bisect-porcelain \
              t3301-notes t3302-notes-index-expensive t3303-notes-subtrees t3304-notes-mixed t3305-notes-fanout t3306-notes-prune t3202-show-branch t4301-merge-tree-write-tree \
              t5318-commit-graph t0007-git-var t6050-replace t9300-fast-import t9350-fast-export t5000-tar-tree t5001-archive-attr t5002-archive-attr-pattern t5003-archive-zip t5004-archive-corner-cases t5607-clone-bundle t6020-bundle-misc \
              t0003-attributes t0020-crlf t0021-conversion t0027-auto-crlf t0012-help t0014-alias t0034-root-safe-directory t1305-config-include t1501-work-tree t1504-ceiling-dirs t5505-remote t5520-pull t5521-pull-options \
              t3101-ls-tree-dirname t3102-ls-tree-wildcards t3103-ls-tree-misc t3104-ls-tree-format \
              t6300-for-each-ref t6301-for-each-ref-errors t6302-for-each-ref-filter t1500-rev-parse t1006-cat-file t1007-hash-object t1300-config t1400-update-ref t1401-symbolic-ref t1402-check-ref-format t1403-show-ref t1503-rev-parse-verify \
              t1600-index t2102-update-index-symlinks t2104-update-index-skip-worktree t2106-update-index-assume-unchanged t2107-update-index-basic \
              t1003-read-tree-prefix t3006-ls-files-long \
              t0001-init t7501-commit-basic-functionality t7502-commit-porcelain t4202-log t4205-log-pretty-formats \
              t6000-rev-list-misc t6006-rev-list-format \
              t6003-rev-list-topo-order t6005-rev-list-count t6009-rev-list-parent t6012-rev-list-simplify t6018-rev-list-glob t6019-rev-list-ancestry-path t6101-rev-parse-parents t6120-describe t7004-tag t1507-rev-parse-upstream t4201-shortlog \
              t0008-ignores t3700-add t3600-rm t7060-wtstatus t7064-wtstatus-pv2 t7061-wtstatus-ignore t7508-status \
              t4000-diff-format t4001-diff-rename t4002-diff-basic t4003-diff-rename-1 t4013-diff-various \
              t4015-diff-whitespace t4017-diff-retval t4033-diff-patience t4050-diff-histogram t4052-stat-output \
              t2000-conflict-when-checking-files-out t2006-checkout-index-basic t2007-checkout-symlink t2008-checkout-subdir t2009-checkout-statinfo \
              t2014-checkout-switch t2060-switch t2070-restore t7102-reset t3200-branch \
              t5300-pack-object t5302-pack-index t5303-pack-corruption-resilience t5313-pack-bounds-checks t5314-pack-cycle-detection t5316-pack-delta-depth t1050-large t5304-prune t1450-fsck t6500-gc t7700-repack t1410-reflog t3903-stash t3904-stash-patch t3905-stash-include-untracked \
              t5802-connect-helper t9850-shell t5400-send-pack t5500-fetch-pack t5510-fetch t5512-ls-remote t5516-fetch-push t5601-clone \
              t3206-range-diff t4200-rerere t6010-merge-base t6403-merge-file t1000-read-tree-m-3way t6400-merge-df t7600-merge t7602-merge-octopus-many t7603-merge-reduce-heads t7605-merge-resolve t6402-merge-rename t3501-revert-cherry-pick t3505-cherry-pick-empty t3508-cherry-pick-many-commits t3400-rebase t3403-rebase-skip; do
    net_env=()
    case "$script" in
        t5570-*|t570[02]-*|t5811-*)
            if port=$(python3 "$root/tests/net_loopback.py" port); then
                net_env=(GIT_TEST_GIT_DAEMON=true LIB_GIT_DAEMON_PORT="$port")
            elif [[ $? == 77 ]]; then
                echo "$script: skipped (loopback sockets forbidden)"
                continue
            else
                exit 1
            fi ;;
        t0301-*)
            python3 "$root/tests/net_loopback.py" unix || {
                [[ $? == 77 ]] || exit 1
                echo "$script: skipped (Unix socket bind/connect forbidden)"
                continue
            } ;;
    esac
    (
        cd "$src/t" || exit 1
        env -i "${net_env[@]}" PATH="$PATH" HOME="$tmp" TMPDIR="$tmp" \
            SUITE="$script" ZIGIT_TEST="$script" ZIGIT="$zigit" BUILT_GIT="$src/git" \
            GIT_TEST_INSTALLED="$bindir" GIT_TEST_EXEC_PATH="$src" \
            TEST_OUTPUT_DIRECTORY="$tmp" GIT_SKIP_TESTS="${skips//$'\n'/ }" \
            sh "./$script.sh" --root="$tmp" --no-color
    ) >"$script.log" 2>&1 || status=1

    # This entire suite requires explicit opt-in to sudo. There are no TAP cases.
    if [[ $script == t0034-* ]] && grep -q '^1\.\.0 # SKIP You must set env var GIT_TEST_ALLOW_SUDO' "$script.log"; then
        echo "$script: skipped (requires GIT_TEST_ALLOW_SUDO=YES)"
        continue
    fi
    if [[ $script == t5812-* ]] && grep -q '^1\.\.0 # SKIP' "$script.log"; then
        echo "$script: skipped (Apache unavailable)"
        continue
    fi
    counts="test-results/$script.counts"
    if [[ ! -s $counts ]]; then
        cat "$script.log" >&2
        echo "$script: no test counts" >&2
        status=1
        continue
    fi
    # Git's own "passed all" line includes skips. Check each TAP skip
    # against the manifest, then use test-lib's counters for the summary.
    awk -v script="$script" -v id="${script%%-*}" '
        FILENAME == ARGV[1] {
            key = $1
            optional = sub(/\?$/, "", key)
            if (index(key, id ".") == 1) { expected[key] = 1; if (optional) maybe[key] = 1 }
            next
        }
        FILENAME == ARGV[2] {
            if (/^not ok /) print
            if (/^ok [0-9]+ # skip /) {
                key = id "." $2
                if (!(key in expected)) {
                    print "Unlisted skip:", $0 > "/dev/stderr"
                    bad = 1
                }
                delete expected[key]
                skipped++
            }
            next
        }
        { n[$1] = $2 }
        END {
            for (key in expected) {
                if (key in maybe) continue
                print "Unused skip:", key > "/dev/stderr"
                bad = 1
            }
            printf "%s: %d passed, %d failed, %d skipped\n", script, n["success"], n["failed"], skipped
            if (bad || !n["total"] || n["failed"] || n["success"] + skipped != n["total"]) exit 1
        }
    ' "$here/skips.txt" "$script.log" "$counts" || status=1
done
exit "$status"
