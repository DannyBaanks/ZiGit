# Sourced by faults.sh after the ref machinery and transport fixture exist.
# Both services run in-process. A failed receive can still exit successfully
# after reporting ng, so inspect refs, packs, locks and the actual injection.
net_fixture() {
    mkdir "$1" && cd "$1" || exit 2
    if [[ $operation == credential-store ]]; then
        args=(credential-store --file=store store)
        echo "https://alice:previous@example.org" >store
        echo "url=https://alice:new@example.org" >request
    else
        ln -s "$ROOT/transport-src" source &&
        git init -q --bare -b main sink &&
        git -C sink config http.receivepack true || exit 2
        if [[ $operation == daemon ]]; then
            args=(daemon --inetd --base-path="$PWD" --export-all --enable=receive-pack)
            python3 "$net_wire" daemon-push >request || exit 2
        else
            args=(http-backend)
            export PATH_INFO=/sink/git-receive-pack REQUEST_METHOD=POST GIT_HTTP_EXPORT_ALL=1
            export GIT_PROJECT_ROOT="$PWD" CONTENT_TYPE=application/x-git-receive-pack-request
            python3 "$net_wire" push >request || exit 2
        fi
    fi
}
net_before() {
    if [[ $operation == credential-store ]]; then
        [[ $(cat store) == https://alice:previous@example.org && ! -e store.lock ]]
    else
        [[ -z $(find sink -name '*.lock' -o -type f \( -path '*/refs/*' -o -path '*/objects/*' -o -path '*/logs/*' \)) ]]
    fi
}
net_after() {
    if [[ $operation == credential-store ]]; then
        [[ $(cat store) == https://alice:new@example.org && ! -e store.lock ]]
    else
        [[ $(git -C sink show-ref | wc -l) == 2 ]] && git -C sink fsck --strict >out 2>err
    fi
}
net_wire="$(dirname "$REF_INJECTOR")/net_wire.py"
for operation in daemon http-backend credential-store; do
    net_fixture "$ROOT/$operation-probe"
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" <request >out && net_after || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A net_seen=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        net_seen[$entry]=$(( ${net_seen[$entry]:-0} + 1 ))
        case "$call" in
            pwrite*) errors=(ENOSPC EIO) ;;
            rename*) ((published+=1)); errors=(EIO) ;;
            write*) [[ $operation == credential-store || $published == 3 ]] || continue; errors=(ENOSPC EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${net_seen[$entry]}:error=$fault"
            net_fixture "$ROOT/$operation-$spec"
            trace_ref "$spec" "$ZIGIT" "${args[@]}" <request >out 2>err || :
            if grep -q '(INJECTED)' "$REF_TRACE" && net_before &&
               "$ZIGIT" "${args[@]}" <request >out && net_after; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec"
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
    [[ $published -ge 5 || ( $operation == credential-store && $published -eq 1 ) ]] || exit 2
done
unset PATH_INFO REQUEST_METHOD GIT_HTTP_EXPORT_ALL GIT_PROJECT_ROOT CONTENT_TYPE

# Start before tracing to isolate the client's socket write. A failed
# replacement must leave the daemon able to return the previous secret.
if python3 "$(dirname "$REF_INJECTOR")/net_loopback.py" unix; then
    mkdir -m 700 "$ROOT/cache" || exit 2
    cache=("$ZIGIT" credential-cache --socket="$ROOT/cache/socket")
    echo url=https://user:old@example.org | "${cache[@]}" store || exit 2
    for fault in EIO ENOSPC; do
        trace_ref "$ref_calls:when=0" "${cache[@]}" get <<<url=https://example.org >out || exit 2
        call=$(sed -nE 's/^ *([0-9]+ +)?(writev?) *\(.*/\2/p' "$REF_TRACE" | head -1)
        spec="$call:when=1:error=$fault"
        if [[ -n $call ]] && ! trace_ref "$spec" "${cache[@]}" store <<<url=https://user:new@example.org 2>err &&
           grep -q '(INJECTED)' "$REF_TRACE" &&
           [[ $("${cache[@]}" get <<<url=https://example.org) == $'username=user\npassword=old' ]]; then
            echo "ok     credential-cache/$spec"
            ((pass+=1))
        else
            echo "FAIL   credential-cache/$spec"
            failed+=("credential-cache/$spec")
            ((fail+=1))
        fi
    done
    "${cache[@]}" exit || exit 2
fi
