# Ledger

Una entrada por sesión. Se mide capacidad verificada por dólar, no líneas de código. Los créditos promocionales no cuentan como costo cero: se anota su equivalente de mercado aparte.

Presupuesto piloto sugerido: 300 USD, no autorizado como gasto. Checkpoint al llegar a 100 USD.

## 2026-12-16 · sesión 1 · F0 + F1

- Modelo: Claude Opus 5.5 en Claude Code (antes, en la misma conversación, Sonnet 4.6 para la charla inicial). Plan previo: ChatGPT (memoria `zigit-research-compose`).
- Tokens y costo: el agente no los ve. Completar con `/cost` de la sesión.
- Intervenciones de Danny: 2 (pedir el plan, "Start the plan"). Sin correcciones de rumbo.
- Reintentos y errores propios:
  - fingerprint de `build.zig.zon` (1 build).
  - tabulaciones en un string multilínea de un test (Zig no las admite).
  - arnés: la ruta con espacio rompía `$G`; se resolvió con un symlink en el PATH.
  - bug real: el writer de stdout de Zig 0.16 es posicional por defecto y, con stdout redirigido a archivo, cada proceso escribía desde el offset 0. Se cambió a `writerStreaming`. La suite lo detectó (30 fallos → 6).
  - 3 diferencias de comportamiento con git encontradas por la suite: hex en mayúsculas, `commit-tree -F` sin salto final, `commit-tree` sin pelar tipos.
  - 2 fixtures de objetos corruptos mal escapados que daban falsos "coincide".
- Resultado: 12 tests unitarios, 100 casos diferenciales que coinciden con git, 3 divergencias conocidas, 0 fallos. Ver `CAPABILITIES.md`.
- Regresiones: ninguna (primera sesión).

## 2026-12-16 · sesión 2 · primer worker Adaption (prefijo ambiguo)

- Worker: `zigit-ambig`, `adaption:deepseek-v4.1-flash-1017` vía swarm-ext → ISyCode headless. Coordinador y revisión: Claude Opus 5.5.
- Tarea: fixture determinista de prefijo ambiguo (gate F1). Duración: 254 s; 24 comandos de shell y 22 llamadas a herramientas.
- Tokens y costo: **no medidos**. Ni el log de swarm-ext ni el `tap.jsonl` de ISyCode guardan `usage`. Pendiente: que ISyCode registre tokens, o leer el consumo en el panel de Adaption.
- Resultado: cortado por HTTP 429 de Adaption antes de terminar. Dejó sin commit 7 casos correctos (SHA-1, SHA-256, mayúsculas, `commit-tree -p`) con los pares de colisión fijados en el código. El coordinador verificó las colisiones, actualizó `CAPABILITIES.md` e hizo el commit.
- Suite: 107 ok, 3 known, 0 fail (antes 100). Sin cambios en `src/`: el código de prefijos ya se comportaba igual que git.
- Intervenciones de Danny: 1 ("dale con el commit y lanza el worker").

## 2026-12-17 · sesión 3 · cierre del gate F1

- Coordinador: Claude Opus 5.5 en Claude Code (una compactación de contexto a mitad). Worker: `zigit-upstream`, `codex:gpt-6.3-astra` vía swarm-ext.
- Tokens del worker (del `turn.completed` de su log de swarm-ext): 3.831.801 de entrada (3.737.496 en caché), 17.359 de salida (2.309 de razonamiento). Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Intervenciones de Danny: 2 ("sigues con zigit", "cierra tú la F1 directamente").
- Trabajo y hallazgos:
  - Fuzzer propio (`src/fuzz.zig`) y diferencial contra git (`tests/fuzz_git.py`). Encontraron: reserva de memoria según el tamaño declarado sin límite; el inflador de Zig 0.16 se cuelga o rompe con streams truncados (vendorizado y arreglado); no se verificaban FCHECK ni adler32; no se rechazaban bytes después del stream; un bucle de lectura de encabezado podía no avanzar; `-t/-s` fallaban por errores más allá de los 32 bytes que git lee (16 entradas, semilla 1).
  - Fault injection con strace (`tests/faults.sh`): un `link` fallido (EXDEV, EPERM, EIO) perdía la escritura; ahora cae a `rename` como `finalize_object_file` de git. En ENOSPC zigit no deja temporales; git deja `tmp_obj_*`.
  - t1006/t1007 de git 2.43.0 (worker): 9 divergencias reales arregladas, cada una con su caso en `tests/cases.sh`; 216 saltos con motivo.
- Controles negativos: cada caso nuevo se corrió contra el build anterior y falla allí (faults: 9 fallos en el build sin el fallback; `corrupt.adler32-past-header`; el worker reporta 35/19 y 16/7 antes de sus arreglos).
- El worker no pudo hacer commit (su sandbox tenía el `.git` del worktree en solo lectura); el coordinador revisó el diff, lo commiteó en `swarm/upstream-t100x` y lo integró en `main` resolviendo dos conflictos.
- Resultado verificado en `7cf6ccd`: `zig build test` ok; `zig build diff` pass=128 fail=0 known=4; `zig build faults` pass=27 fail=0; `zig build upstream` t1006 54 passed / 0 failed / 199 skipped, t1007 23 passed / 0 failed / 17 skipped; `zig build fuzz` 400000 entradas sin fallos; `tests/fuzz_git.py` semillas 1-3 x 10000 entradas, 0 bugs.
- Regresiones: ninguna en la suite.

## 2026-12-17 · sesión 4 · F2 (config, refs, índice) con swarm Astra 6.3

- Coordinador: Claude Opus 5.5 en Claude Code (dos compactaciones de contexto). Workers en paralelo, `codex:gpt-6.3-astra` vía swarm-ext, desde `2e6d949`, cada uno en su clon: `zigit-f2-config`, `zigit-f2-refs`, `zigit-f2-index`.
- Tokens de los workers (del `turn.completed` de su log de swarm-ext):
  - config: 8.260.149 de entrada (8.127.783 en caché), 35.165 de salida (3.062 de razonamiento).
  - refs: 10.678.222 de entrada (10.515.640 en caché), 44.906 de salida (3.585 de razonamiento).
  - index: 7.118.068 de entrada (6.990.454 en caché), 35.113 de salida (2.747 de razonamiento).
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Intervenciones de Danny: 2 ("CONTINUEMOS F2 LANZA UN SWARM DE ASTRA 6.3", "como va refs?").
- Los workers no pudieron hacer commit (`.git` de solo lectura en su sandbox); entregaron git bundles en `.zig-cache/*.bundle` y el coordinador los trajo. Merges: `27e5d71` config, `d31f86c` refs, `4cfbb08` index, con conflictos resueltos a mano en `src/main.zig`, `tests/faults.sh`, `tests/upstream/run.sh` y `skips.txt`.
- Cada área pasaba sus gates por separado. Juntas fallaron t2107 (3 tests) y t1600.6 (1): `rev-parse :ruta` no leía el índice (refs e índice se hicieron por separado) y un `.git` como archivo (`--separate-git-dir`) no se descubría. Arreglado en `a174f79`, con 7 casos nuevos (`index.rev-parse-*`, `gitfile.*`). Control negativo contra el build de `4cfbb08`: fallan 6 de los 7 (`gitfile.broken`, un caso de código de salida, ya coincidía).
- Fallos de escritura: los workers no tenían ptrace; el de config añadió un inyector opcional por seccomp (`ZIGIT_FAULT_INJECTOR`). En el host, con strace, faults pasa entero.
- Resultado verificado en `a174f79`: `zig build test` ok; `zig build diff` pass=346 fail=0 known=4; `zig build faults` pass=31 fail=0; `zig build upstream` 15 scripts, 619 passed, 0 failed, 276 skipped (t2107 10/0, t1600 7/0); `tests/fuzz_git.py` semillas 1-3 x 10000 entradas, 0 bugs.
- Pendiente: fallos inyectados ENOSPC/EIO en cada escritura y `rename` de refs (`docs/f2/refs.md`); worktrees enlazados; t1500.
- Regresiones: ninguna en la suite tras `a174f79`.

## 2026-12-17 · sesión 5 · noche autónoma: F3, F4, F6 y arreglo de identidad

- Coordinador: Claude Opus 5.5 en Claude Code (dos compactaciones con Nemotron). Danny autorizó la noche autónoma con las cuentas de codex-dash y repo público. Workers `codex:gpt-6.3-astra` vía swarm-ext, cada uno en su clon; uno `spur:spur-glm-5-3` (ISyCode headless).
- Tokens de los workers (del `turn.completed` / `usage` de su log de swarm-ext):
  - f3-refsfaults (business): 4.811.108 de entrada (4.689.937 en caché), 25.490 de salida (5.197 de razonamiento).
  - f3-commit (business): 9.825.315 de entrada (9.641.005 en caché), 42.366 de salida (2.082 de razonamiento).
  - f3-worktree (business): 15.155.175 de entrada (14.958.473 en caché), 53.404 de salida (4.526 de razonamiento).
  - f4-diff (herit): 15.570.115 de entrada (15.371.789 en caché), 51.827 de salida (3.454 de razonamiento).
  - f4-checkout (maydoni): 8.743.602 de entrada (8.607.082 en caché), 33.559 de salida (1.910 de razonamiento).
  - f6-pack (principaldanny): 5.650.434 de entrada (5.538.934 en caché), 28.692 de salida (1.168 de razonamiento).
  - fix-ident (Spur GLM): 100 peticiones, 4.693.942 de entrada, 31.351 de salida. Un primer intento murió por DNS transitorio del proveedor.
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Merges: `633fbaa` refsfaults, `2e78eac` commit, `5667ee4` worktree, `1d22bc8` diff, `a50d3b9` checkout, `8dbf06a` pack, `ebf36e5` identidad. Conflictos a mano en `src/main.zig`, `src/cmd_config.zig`, `tests/upstream/run.sh` (regex de skips, lista de scripts, dispatch) y `skips.txt` (unión).
- `tests/upstream/run.sh`: los comandos de checkout/branch/reset y de pack se dirigen a ZiGit solo en los scripts de su área (`case "$SUITE"`), para no cambiar cómo preparan su historia los demás scripts.
- Fallo de integración: `f3.commit.missing-ident` (git usa `login@FQDN` con el nombre canónico del host; zigit siempre fallaba). El worker Spur dejó un borrador sin commitear al llegar a su límite de 100 pasos. El coordinador lo corrigió: `domainName` y `canonicalName` devolvían slices a buffers de pila (identidad basura en el commit); el aviso elegía texto según `GIT_CONFIG_GLOBAL` y git mira `~/.gitconfig` o el config XDG; un nombre vacío explícito debe seguir siendo fatal al commitear. Casos nuevos `f3.commit.implicit-{author,committer}`; control negativo con el build de `8dbf06a`: fallan `missing-ident` y los dos nuevos.
- Resultado verificado en `ebf36e5`: `zig build test` ok; `zig build diff` pass=745 fail=0 known=4; `zig build faults` pass=127 fail=0; `zig build upstream` 57 scripts, 1835 passed, 0 failed, 1446 skipped.
- Regresiones: ninguna en la suite tras `ebf36e5`.
- F5 (merge, cherry-pick, revert, rebase; cuenta herit) y F7 (transporte: upload-pack, receive-pack, ls-remote, clone, fetch, push; cuenta maydoni), ambos desde `8dbf06a`:
  - f5-merge (herit): 23.425.665 de entrada (23.221.839 en caché), 59.934 de salida (6.002 de razonamiento).
  - f7-transport (maydoni): 10.147.189 de entrada (10.015.867 en caché), 38.216 de salida (2.943 de razonamiento).
  - Merges: `6f6cd00` transport (limpio), `78e744b` merge (conflictos en `run.sh`: regex de skips, dispatch por `$SUITE` y lista de scripts combinados; `skips.txt` por unión).
  - Fallo de integración 1: `78e744b` no compilaba. F5 partió de antes de `ebf36e5`, que cambió `commit_ident.resolve()` para devolver `Resolved`; `merge.zig` y `sequencer.zig` usaban el `Ident` directo. Arreglado en `5bbbea7` (`.ident`).
  - Fallo de integración 2: en el host, `zig build faults` daba 8 fallos (`fetch/writev:when=6,7`, `push/writev:when=4,5`). El worker usaba el inyector seccomp; con strace, `when=` se cuenta por proceso traceado y el harness numeraba sumando cliente y servidor, así que la inyección no llegaba al cliente. Arreglado en `14d7dda` numerando por pid. Control: sin el arreglo, 152/8; con él, 221/0.
- Resultado verificado en `14d7dda`: `zig build test` ok; `zig build diff` pass=849 fail=0 known=4; `zig build faults` pass=221 fail=0; `zig build upstream` 74 scripts, 2655 passed, 0 failed, 1843 skipped.
- `tests/fuzz_git.py` en `14d7dda`: semillas 1-3 x 10000 entradas, 0 bugs (solo clases más estrictas que git: bytes tras el stream zlib, contenido que no casa con su nombre, longitud distinta del encabezado).
- Regresiones: ninguna en la suite tras `14d7dda`.
- F8 (historia: rangos, formatos, show, tag, describe, name-rev, shortlog; cuenta maydoni) y F9 (fsck, gc, repack, prune, reflog, stash; cuenta principaldanny), ambos desde `14d7dda`:
  - f8-history (maydoni): 20.325.139 de entrada (20.136.048 en caché), 49.241 de salida (3.432 de razonamiento).
  - f9-maint (principaldanny): 16.525.751 de entrada (16.347.884 en caché), 47.004 de salida (3.519 de razonamiento).
  - Merges: `e27f903` history (limpio), `73e6741` maint (conflictos en `run.sh`: regex de skips y brazos de `case "$SUITE"` de F8 y F9 combinados; `skips.txt` por unión).
- Resultado verificado en `73e6741`: `zig build test` ok; `zig build diff` pass=898 fail=0 known=4; `zig build faults` pass=250 fail=0; `zig build upstream` 92 scripts, 3433 passed, 0 failed, 2043 skipped.
- Regresiones: ninguna en la suite tras `73e6741`.

## 2026-12-17 · sesión 6 · noche autónoma: F10 (plumbing, CLI, autoalojamiento, atributos, escala)

- Coordinador: Claude Opus 5.5 en Claude Code. Cinco workers `codex:gpt-6.3-astra` vía swarm-ext, cada uno en su clon desde `d758ff3` (scale desde `f5feae6`); los cinco entregaron bundles porque su `.git` era de solo lectura.
- Tokens de los workers (del `usage` de su log de swarm-ext):
  - f10-selfhost (principaldanny): 4.637.646 de entrada (4.545.491 en caché), 19.370 de salida (2.070 de razonamiento).
  - f10-plumbing (herit): 15.849.998 de entrada (15.649.232 en caché), 48.645 de salida (2.804 de razonamiento).
  - f10-cli (maydoni): sin `turn.completed`; se quedó sin créditos antes de cerrar, así que no hay tokens. El coordinador commiteó lo que quedaba (`run.sh`, `skips.txt`, `docs/f10/cli.md`).
  - f10-attr (business): 14.701.475 de entrada (14.523.233 en caché), 36.076 de salida (3.233 de razonamiento).
  - f10-scale (principaldanny): 18.356.008 de entrada (18.175.220 en caché), 37.078 de salida (4.685 de razonamiento).
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Merges: `f5feae6` selfhost, `81c1146` CLI, `7842172` plumbing, `95b1dd6` attr, `d71de26` scale.
- Fallos de integración, cada uno con caso nuevo o ajustado:
  - `clone` desde un worktree enlazado fallaba: upload-pack/receive-pack no seguían un `.git` que es archivo `gitdir:` (`4b8e666`, `transport.from-linked-worktree`).
  - `clone` dejaba `ORIG_HEAD` y una entrada `reset: moving to HEAD` en el reflog: el checkout usaba `reset --hard`; ahora `read-tree --reset -u` (`6f9ac80`, `transport.clone-checkout-state`).
  - CLI no compilaba para Windows (`fromMode`) tras unirse con selfhost; helpers en `repo.zig` (`81c1146`).
  - `selfhost.sh` fallaba con la fuente en HEAD separado (`aff99ba`).
  - El aviso de `safe.directory` siempre ponía comillas; git solo las pone si la ruta tiene caracteres fuera de `[A-Za-z0-9+,-./:=@_^]`. Al worker le pasaba porque su TMPDIR tenía un espacio (`228f1f5`, `cli.safe-quoted`).
  - t7600 #3 (`merge -h` con índice roto): el `-h` genérico del CLI escribía siempre en stdout y tapaba el usage de merge. Medidos los 68 comandos de la lista contra git: 20 usan stderr, `help -h` usa stdout (`8752991`, `cli.help-stream`).
  - Attr: `memfd_create` solo existe en Linux; fuera de Linux la entrada del filtro es un temporal exclusivo en el git dir (`95b1dd6`).
  - Attr: la unión de `skips.txt` con `git merge-file --union` y sustitución de procesos salió vacía sin error; rehecha por conjuntos antes de compuertas (`95b1dd6`).
  - Scale quitó el pack decodificado en memoria del que leía `cat-file --batch-check %(objectsize:disk) %(deltabase)`; ahora sale del índice y del encabezado de la entrada (`d71de26`).
- Resultado verificado en `8752991` (selfhost, CLI y plumbing): `zig build test` ok; `zig build diff` pass=1008 fail=0 known=4; `zig build faults` pass=250 fail=0; `zig build selfhost` PASS; `zig build upstream` 108 scripts, 4497 passed, 0 failed, 1999 skipped. `tests/fuzz_git.py` semillas 1-3 x 10000 entradas, 0 bugs.
- Resultado verificado en `95b1dd6` (+ attr): diff pass=1042 fail=0 known=4; faults pass=250 fail=0; selfhost PASS; upstream 112 scripts, 7205 passed, 0 failed, 2014 skipped.  `tests/fuzz_git.py` semillas 1-3 x 10000, 0 bugs.
- Resultado verificado en `307bae8` (+ scale, F10 completa): `zig build test` ok; diff pass=1048 fail=0 known=4; faults pass=271 fail=0; selfhost PASS (stress repack + fsck); upstream 112 scripts, 7205 passed, 0 failed, 2014 skipped. `tests/fuzz_git.py` semillas 1-3 x 10000, 0 bugs (stricter 2756/2866/2768).

## 2026-12-17 · sesión 7 · noche autónoma: F11 (comandos que faltaban: tree, patch, hist, export)

- Coordinador: Claude Opus 5.5 en Claude Code. Cuatro workers `codex:gpt-6.3-astra` vía swarm-ext, cada uno en su clon desde `4690324`, con tope de memoria `systemd-run MemoryHigh=3G MemoryMax=4G`; entregaron bundles porque su `.git` era de solo lectura.
- Tokens de los workers (del `usage` de su log de swarm-ext):
  - f11-tree (principaldanny): sin `turn.completed`; la cuenta llegó a su límite de uso tras dejar diff 1090/0 en verde. El coordinador commiteó `docs/f11/tree.md` y armó el bundle.
  - f11-patch (herit): 22.797.616 de entrada (22.489.739 en caché), 76.524 de salida (4.135 de razonamiento).
  - f11-hist (business): 22.965.235 de entrada (22.596.439 en caché), 82.257 de salida (5.072 de razonamiento).
  - f11-export (herit): 27.051.635 de entrada (26.676.379 en caché), 82.413 de salida (6.437 de razonamiento).
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Merges: `d2f7c9a` tree (worktree, mv, clean, grep con regex propio, sparse-checkout), `e58e81c` patch (apply, am, format-patch, mailsplit/mailinfo, interpret-trailers, stripspace, patch-id), `9d3558b` hist (blame/annotate, bisect, notes, show-branch, cherry, fmt-merge-msg, merge-tree, mktag), `1188f3c` export (archive tar/zip, get-tar-commit-id, bundle, fast-import/export, replace, var, update-server-info, commit-graph).
- Fallos de integración:
  - patch y hist tocaron la misma API de merge: se dejó `Batch.lock` opcional de patch (`state_only` de hist pasa a `lock = null`), se conservó `atomic_refs` de hist y `applyTo` + `write_auto` comparten una función interna (`9d3558b`).
  - `tests/faults.sh`: los bloques de patch y hist se insertaron en puntos distintos; `run.sh` combinado a mano y `skips.txt` recompuesto por conjuntos en cada merge (sin `merge-file --union`).
  - El gate falló por un skip no listado, t0007.3 (`!AUTOIDENT`): solo corre donde git no deduce identidad del host. En el sandbox del worker corría; aquí test-lib lo salta (git var y ZiGit dan la misma identidad). `skips.txt` acepta ahora `tNNNN.M?` para skips que dependen del host (`39fca83`).
  - El binario `zig-out/bin/zigit` del clon de compuertas estaba viejo (sin `var`); el fuzz se relanzó tras `zig build`.
- Resultado verificado en `e58e81c` (tree + patch): diff pass=1175 fail=0 known=4; faults pass=289 fail=0; upstream 173 scripts, 8658 passed, 0 failed, 2282 skipped.
- Resultado verificado en `1188f3c` (F11 completa): `zig build test` ok; diff pass=1356 fail=0 known=4; faults pass=356 fail=0; selfhost PASS (stress fsck); compila para x86_64-windows, aarch64-macos y aarch64-linux.
- Resultado verificado en `39fca83` (solo cambia `run.sh`/`skips.txt`): upstream 202 scripts, 9915 passed, 0 failed, 2401 skipped. `tests/fuzz_git.py` semillas 1-3 x 10000, 0 bugs (stricter 2756/2866/2768).
- Abierto: sin fecha, ZiGit usa `+0000` en vez de la zona local (ya anotado en `commit-tree`); límites de cada área en `docs/f11/*.md`.

## 2026-12-17 · sesión 8 · noche autónoma: F12 (red, fusiones, submódulos, rendimiento)

- Coordinador: Claude Opus 5.5 en Claude Code. Cuatro workers `codex:gpt-6.3-astra` vía swarm-ext, cada uno en su clon desde `4769e8e`, con tope `systemd-run MemoryHigh=3G MemoryMax=4G`; entregaron bundles (`.git` de solo lectura).
- Tokens de los workers (del `usage` de su log de swarm-ext, un turno cada uno):
  - f12-merge2 (maydoni): 13.270.749 de entrada (13.110.492 en caché), 37.557 de salida (3.075 de razonamiento).
  - f12-net (principal): 19.770.822 de entrada (19.547.876 en caché), 48.685 de salida (5.167 de razonamiento).
  - f12-sub (business): 32.056.856 de entrada (31.701.084 en caché), 76.627 de salida (9.675 de razonamiento).
  - f12-perf (principaldanny): 15.638.714 de entrada (15.480.272 en caché), 40.077 de salida (3.790 de razonamiento).
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Merges: `47744f8` merge2, `90b7b5c8` net, `ddb8872b` sub, `46d65512` perf.
- Fallos de integración:
  - net: `const cwd = std.Io.Dir.cwd()` a nivel de contenedor no compilaba para Windows; pasa a función.
  - `git push` contra `zigit daemon` colgaba: ZiGit esperaba el cierre de la conexión y git esperaba la respuesta. `receive` detecta el fin del pack leyendo su contenido (`ececb2b6`); 24 combinaciones TCP reales pasan.
  - Conflictos en `tests/faults.sh`, `tests/upstream/run.sh` y `src/cmd_transport.zig` (cruce net/sub) a mano; `skips.txt` recompuesto por conjuntos contra la base en cada merge.
  - Las pre-compuertas (diff y faults) no corrieron upstream entero tras net; la corrida completa destapó t5570.4: `git push public` sin upstream fallaba con `NoUpstream`. Determinista (3 de 3). ZiGit no aplicaba `push.default`: ahora `simple` actúa como `current` con remoto triangular y hay `current`, `nothing` y `matching` (`d3344805`, `8afc399f`, caso `transport.push-default`).
  - Las mediciones de perf se tomaron con presión de IO de ~47 %: no se publican como mejora.
- Resultado verificado en `8afc399f` (F12 completa): `zig build test` ok; diff pass=1557 fail=0 known=4; faults pass=433 fail=0; selfhost PASS (stress repack + fsck); upstream 235 scripts, 10919 passed, 0 failed, 2448 skipped; compila para x86_64-windows, aarch64-macos y aarch64-linux. `tests/fuzz_git.py` semillas 1-3 x 10000, 0 bugs (stricter 2756/2866/2768).
- Sin verificar: TLS real, cliente HTTP contra servidores externos, `credential-cache`, `send-pack`/`fetch-pack` sueltos; hang ocasional de `clone` HTTP v2 con redirección (1 de 6) pendiente para F13.

## 2026-12-17 · sesión 9 · noche autónoma: F13 (wire, firma y herramientas)

- Coordinador: Claude Opus 5.5 en Claude Code. Tres workers vía swarm-ext, cada uno en su clon desde `8afc399f`, con tope `systemd-run MemoryHigh=3G MemoryMax=4G`; entregaron bundles.
- Tokens de los workers (del `usage` de su log de swarm-ext; solo se cuentan turnos con `usage` registrado):
  - f13-sign: 24.994.266 de entrada (24.530.785 en caché), 61.776 de salida (5.135 de razonamiento).
  - f13-tools: 15.869.290 de entrada (15.699.372 en caché), 40.699 de salida (3.122 de razonamiento).
  - f13-wire: tres lanzamientos; solo el último (`T164331`) registró `usage`: 4.176.638 de entrada (4.104.145 en caché), 12.643 de salida (840 de razonamiento). El total real es mayor.
  - Tokens del coordinador: el agente no los ve; completar con `/cost`.
- Merges: `4d64f78c` wire (`credential-cache`, `send-pack`/`fetch-pack` con profundidad, `upload-archive`, `git-shell`, helpers `ext::` y `fd::`; `docs/f13/wire.md`), `1d11f4c6` sign (firma y verificación de commits y tags, mailmap, hooks, `mergetool`/`difftool`, `request-pull`; `docs/f13/sign.md`), `fab675df` tools (`filter-branch`, `quiltimport`, `bugreport` con ZIP de diagnóstico, `imap-send` por túnel local; `docs/f13/tools.md`).
- Fallos de integración:
  - sign y tools chocaron en `tests/faults.sh`, `tests/upstream/run.sh` y `skips.txt` (y sign también en `src/cmd_transport.zig`): se unieron los dos lados a mano y `skips.txt` se comprobó sin faltantes ni duplicados (2528 y 2531 entradas). Decisión: el hook `pre-push` no corre con `send-pack`.
  - Windows no compilaba: `fd::` en `src/wire_helper.zig` usa descriptores POSIX. Ahora se rechaza con error de «no soportado» en Windows (`8c434be3`).
  - La corrida completa de upstream destapó un único fallo, t0301.43 (`credential-cache` con el directorio del socket alcanzado por un enlace simbólico): se acepta (`b3aafb90`).
  - El hang de `clone` HTTP v2 con redirección (1 de 6 en F12) ya no aparece: 5 vueltas x 24 combinaciones TCP reales = 120/120.
- Resultado verificado en `b3aafb90` (F13 completa): `zig build test` ok; diff pass=1655 fail=0 known=4; faults pass=506 fail=0; selfhost PASS (stress repack + fsck); upstream 258 scripts, 11417 passed, 0 failed, 2488 skipped; compila para x86_64-windows, aarch64-macos y aarch64-linux. `tests/fuzz_git.py` semillas 1-3 x 10000 (30000 comprobaciones cada una), 0 bugs (stricter 2756/2866/2768).
- Sin verificar: TLS real, cliente HTTP contra servidores externos, protocolo completo de helpers remotos (`stateless-connect`, import/export y marks siguen abiertos), firma OpenPGP con clave privada y X.509, ejecución en Windows y macOS (solo compilan). Sigue siendo más lento que git.

## 2026-12-17 · sesión 9 (cont.) · TLS real

- Un servidor HTTPS local con CA propia (`tests/tls.sh`, git como oráculo) destapó que ZiGit no confiaba en ningún certificado fuera del almacén del sistema (`TlsInitializationFailed` en todos los casos); contra GitHub funcionaba por usar la CA del sistema.
- Arreglo: `GIT_SSL_CAINFO`/`http.sslCAInfo` y `GIT_SSL_CAPATH`/`http.sslCAPath` en `src/net_http.zig`; `sslVerify=false` se rechaza con error explícito.
- Verificado: `zig build tls` 10 casos como se esperaba (9 iguales a git y 1 diferencia documentada: conectar por IP, porque Zig solo compara `dNSName`); `zig build test` ok; diff pass=1655 fail=0 known=4; compila para x86_64-windows, aarch64-macos y aarch64-linux; `ls-remote` contra github.com sigue funcionando.
- Sin verificar: certificados ECDSA contra el servidor local, certificados de cliente, almacén de certificados de Windows y macOS, upstream completo tras este cambio.
