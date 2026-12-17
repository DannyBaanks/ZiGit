t perf.graph exact '
git init -q && git commit -qm one --allow-empty && git branch side &&
git commit -qm two --allow-empty && git commit-graph write --reachable &&
$G rev-list --all --count && $G -c core.commitGraph=false rev-list --count --all &&
git commit -qm three --allow-empty && $G rev-list --all --count &&
git replace HEAD HEAD~1 && $G rev-list --all --count
'
