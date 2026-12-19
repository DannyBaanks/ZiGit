# Capacidades

Oráculo: git 2.43.0. Suite: `tests/cases.sh` (`zig build diff`). Además: `zig build faults` (escrituras bajo fallos inyectados con strace), `zig build upstream` (scripts de git 2.43.0 listados en `tests/upstream/`), `zig build fuzz` y `tests/fuzz_git.py` (lector contra git). Los conteos salen de cada corrida; la última está en `LEDGER.md`. Estados: **sí** (probado contra git), **parcial** (lo que falta está listado), **no**.

## Formato y almacenamiento

| Capacidad | Estado | Casos |
|---|---|---|
| Loose objects: `"<tipo> <tamaño>\0" + payload`, zlib | sí | `hash.*`, `write.*`, `cat.*` |
| SHA-1 y SHA-256 (`extensions.objectformat`) | sí | `*.sha256*` |
| Escritura atómica, archivo 0444, no reescribe objetos existentes | sí | `write.idempotent`, `write.object-is-readonly` |
| Escritura bajo fallos: disco lleno, EIO, `link` fallido (cae a `rename` como git), `mkdir` fallido, sin `O_TMPFILE`, `objects/` de solo lectura; nunca deja temporales ni objetos a medias | sí | `tests/faults.sh` |
| Lectura valida zlib (FCHECK, adler32), encabezado, tamaño y hash | sí, más estricto que git | `corrupt.*`, `tests/fuzz_git.py` |
| `-t`/`-s` leen solo los 32 bytes de encabezado, como git: la corrupción posterior no se ve | sí | `corrupt.adler32-header-ok`, `corrupt.adler32-past-header` |
| Tamaños frontera (0, 1, 32 KiB, 64 KiB, 1 MiB+1, 3 MB) | sí | `hash.sizes`, `write.sizes`, `cat.big` |
| Descubrir `.git` subiendo directorios (también repos bare anidados), `$GIT_DIR` | sí | `write.from-subdir`, `write.git-dir-env`, `write.nested-bare` |
| `.git` como archivo (`gitdir:`): submódulos y `--separate-git-dir`, con la raíz de trabajo donde está el archivo | sí; worktrees enlazados no | `gitfile.*` |
| Config: parser completo (BOM, subsecciones, continuaciones, comentarios), ámbitos system/XDG/global/local/worktree/env, `include.path`; el editor conserva bytes, comentarios y espacios, con lock y `rename` | parcial: sin `includeIf`, `-c`, `GIT_CONFIG_PARAMETERS`; ver `docs/f2/config.md` | `config.*` |
| Refs: sueltas y `packed-refs` (con líneas peladas), symrefs, reflogs, transacciones con locks | parcial: sin worktrees enlazados ni otros backends; sin journal ante fallo a mitad de varias publicaciones; ver `docs/f2/refs.md` | `refs.*` |
| Revisiones: hex completo y prefijo, nombres de ref en el orden de git, `@`, `^`, `~`, `^{tipo}`, `^{}`, `x@{n}`, `x@{fecha}`, `x:ruta`, `:ruta` y `:N:ruta` desde el índice. `cat-file` y `commit-tree` usan este resolvedor | parcial: sin álgebra de rangos (`a..b`, `^x`) ni `:/texto` | `refs.*`, `index.rev-parse-*` |
| Índice DIRC v2, v3 y v4 (prefijos comprimidos), extensión TREE, flags extendidos, checksum SHA-1/SHA-256, lock + `rename` | parcial: descarta extensiones opcionales que no sean TREE; sin split/sparse index ni `index.skipHash`; ver `docs/f2/index.md` | `index.*` |
| `repositoryformatversion` 0/1, extensiones desconocidas rechazadas | parcial: sin casos de prueba de extensiones aún | |
| Packfiles: lectura (`.idx` v1/v2, deltas OFS/REF, índices inversos) y escritura atómica (`tmp_pack_*`, índice al final) | parcial: sin thin packs, `--strict`, alternates, `--revs`; bitmaps y cruft packs con casos en `tests/cases.d/scale.sh` y `tests/cases.d/maint_corrupt.sh`, incluidos límites EWAH y errores de lectura de cruft; clon local verificado con un blob de 315 000 000 bytes (`cmp` y `git fsck --full --strict`); ver `docs/f6/pack.md` | `pack.*`, t5300-t5316, t1050 |

## Comandos

| Comando | Estado | Falta |
|---|---|---|
| `init` | parcial | sin hooks ni `info/exclude` de plantilla; no lee `init.defaultBranch` ni `$GIT_DIR`; sin `--template`, `--shared`, `--separate-git-dir`; no imprime el hint de rama por defecto |
| `hash-object` | parcial | `-t`, `-w`, `--stdin` (una sola vez), `--literally` (tipos arbitrarios, también largos), `--`; falta `--stdin-paths`, `--path`, `--no-filters` y filtros (CRLF, attributes). La validación tipo fsck cubre los casos probados, no todos los chequeos de fsck, y sus mensajes difieren salvo los de árboles (corto, modo, nombre vacío, `duplicateEntries`) |
| `cat-file` | parcial | `-t -s -e -p` (modos incompatibles y argumentos de más dan 129 como git; `-e` no lee el encabezado; tipos desconocidos y encabezados de más de 32 bytes fallan con el mensaje de git) y `<tipo> <objeto>` con pelado tag→objeto y commit→tree; nombres: hex completo o prefijo único de 4+ (sin importar mayúsculas); prefijo ambiguo falla como git, también en `commit-tree -p` (`cat.ambiguous-*`, `commit.ambiguous-*`). Revisiones por el resolvedor de refs (fila de arriba). Falta `--batch*`, `--textconv`, `--filters`, `--allow-unknown-type` |
| `mktree` | parcial | `--missing`; falta `-z` y `--batch` |
| `commit-tree` | parcial | `-p -m -F`, padres duplicados, limpieza de identidad, fechas crudas `<seg> <tz>` y `@<seg> <tz>`; falta `-S`/gpg, otros formatos de fecha, zona horaria local (sin fecha usa `+0000`), identidad desde `~/.gitconfig` o del sistema |
| `config` | parcial | lectura (`--get*`, `-l`, `-z`, `--show-origin/scope`, `--default`, tipos), escritura (`--add`, `--unset*`, `--replace-all`, secciones) con filtros regex propios (sin backreferences). Falta `includeIf`, `--edit`, `--url`, colores, fechas de expiración; textos de uso abreviados |
| `update-ref` | parcial | `-d`, `--no-deref`, `-m`, `--create-reflog`, `--stdin` (`-z`, start/prepare/commit/abort). Falta paridad completa de mensajes de uso |
| `symbolic-ref`, `check-ref-format`, `show-ref` | parcial | sin `show-ref --exclude-existing` |
| `for-each-ref` | parcial | átomos `refname`, `objectname`, `objecttype`, `symref` y formas cortas; orden por `refname`. Falta el resto del lenguaje de formato y orden |
| `rev-parse` | parcial | revisiones, `--verify`, `-q`, `--short`, `--symbolic-full-name`, `--abbrev-ref`, `--git-dir`, `--absolute-git-dir`, `--is-bare-repository`, `--is-inside-work-tree`, `--show-toplevel`, `--show-prefix`, `--git-path`. Falta álgebra de rangos y el resto de opciones; t1500 no se reclama |
| `update-index` | parcial | ver `docs/f2/index.md`: `--add/--remove/--force-remove/--replace`, `--cacheinfo`, `--stdin`, `--index-info`, `--chmod`, assume-unchanged, skip-worktree, versión, `--refresh` básico. Falta `--again`, `--split-index`, `--untracked-cache`, filtros CRLF/attributes |
| `ls-files` | parcial | `-c -s -u -d -m -o -t -v -z`, `--debug`, `--full-name`, rutas literales y prefijos. Falta pathspec general, excludes, `--directory` |
| `write-tree`, `read-tree` | parcial | `write-tree` con `--missing-ok` y `--prefix`; `read-tree` solo `--empty` y `--prefix`, sin merges de varios árboles ni checkout |
| `add`, `rm`, `status`, `check-ignore` (reglas de ignore) | parcial | ver `docs/f3/worktree.md` |
| `init`, `commit`, `log`, `rev-list` | parcial | identidad implícita como git (FQDN por nombre canónico, gecos); ver `docs/f3/commit.md` |
| `diff`, `diff-tree`, `diff-index`, `diff-files` | parcial | Myers (heurística de indentación), `--minimal`, `--patience`, `--histogram`, renombres y copias, `--stat`; falta diff combinado, etapas sin fusionar, color, pickaxe, `--check`, attributes; ver `docs/f4/diff.md` |
| `checkout`, `switch`, `restore`, `reset`, `branch`, `checkout-index`, `read-tree -m` (1 y 2 árboles) | parcial | sin upstream tracking ni rollback entre archivos; ver `docs/f4/checkout.md` |
| `show-index`, `verify-pack`, `index-pack`, `unpack-objects`, `pack-objects`, `count-objects` | parcial | ver `docs/f6/pack.md` |
| `merge`, `merge-base`, `merge-file`, `read-tree -m` (3 vías), `cherry-pick`, `revert`, `rebase` | parcial | merge ort de dos cabezas con estado y recuperación; sin bases virtuales recursivas, renombres complejos ni conflictos dir/archivo; sin rebase interactivo, autostash, rerere ni backend apply; ver `docs/f5/merge.md` |
| `ls-remote`, `clone`, `fetch`, `push`, `upload-pack`, `receive-pack` | parcial | transporte local (ruta y `file://`); servidor v0/v1/v2 probado contra git real; cliente solo protocolo v0; sin smart HTTP, shallow, partial clone, hooks ni mirror; ver `docs/f7/transport.md` |
| `log`, `rev-list`, `rev-parse` (rangos), `show`, `tag`, `describe`, `name-rev`, `shortlog` | parcial | rangos `A..B`, `A...B`, `^A`, `--not`, `A^@/^!/^-`, selección de refs con globs y `--exclude`; filtros de fecha, autor y grep; formatos pretty. Sin equivalencia de parches, grafo, bisect, reflog walk, seguimiento de renombres, color ni firma de tags; ver `docs/f8/history.md` |
| `fsck`, `gc`, `repack`, `prune`, `prune-packed`, `count-objects -H`, `pack-refs`, `reflog`, `stash` | parcial | fsck parcial (orden y mensajes pueden diferir); `gc --cruft --prune=never` conserva los objetos inalcanzables y `repack -b` escribe bitmaps; sin alternates, shallow, MIDX, commit-graph ni GC en segundo plano; sin journal global entre fases de GC; ver `docs/f9/maint.md` |

## Divergencias conocidas

- `cat-file` sobre un objeto cuyo contenido no coincide con su nombre: git lo imprime; zigit falla (`corrupt.hash-mismatch`).
- Encabezado que declara más bytes de los que hay: git imprime lo que hay y sale con 0; zigit falla (`corrupt.size-too-big`).
- Contenido más largo de lo que declara el encabezado: git imprime todo y sale con 0; zigit falla (`corrupt.trailing-garbage`).
- Bytes después del stream zlib en un blob: git hace streaming de blobs con `cat-file -p` y no mira más allá; zigit lo rechaza en todos los tipos (`corrupt.zlib-trailing-blob`).
- Mensajes de uso (exit 129) y de fsck en `hash-object` difieren en el texto; los casos `exit` solo comparan código, stdout y estado.

## Gate F1 (cerrado 2026-12-17)

- Fuzzing del lector: `zig build fuzz` (propio, sin crashes ni fugas) y `tests/fuzz_git.py` (contra git, 3 semillas x 10000 entradas, 0 bugs; solo las clases más estrictas listadas arriba).
- Fault injection: `zig build faults`, 27 casos.
- Tests upstream de git 2.43.0: `zig build upstream`. Pasan todos los tests no saltados de t1006 y t1007; los 216 saltos, cada uno con su motivo, están en `tests/upstream/skips.txt` y los totales en `tests/upstream/REPORT.md`.
- El inflador zlib de Zig 0.16 está vendorizado con arreglos en `src/vendor/flate/` (MIT): stream truncado, FCHECK y adler32.

## Gate F2 (integrado 2026-12-17)

- Tres áreas hechas en paralelo (config, refs, índice) y unidas en `main`; detalle, límites y reproducciones en `docs/f2/{config,refs,index}.md`.
- Tests upstream añadidos: t1300, t1400, t1401, t1402, t1403, t1503, t1600, t2102, t2104, t2106, t2107, t1003, t3006. Pasan todos los no saltados; cada salto tiene motivo en `tests/upstream/skips.txt`.
- Fallos de escritura de config e índice en `tests/faults.sh`. Los de refs bajo ENOSPC/EIO en cada escritura y `rename` (con strace) siguen pendientes; solo hay la prueba con `ulimit -f 0` descrita en `docs/f2/refs.md`.

## Gates F3, F4 y F6 (integrados 2026-12-17)

- F3: fallos inyectados en refs y worktrees enlazados (`docs/f3/refsfaults.md`), `init/commit/log/rev-list` (`docs/f3/commit.md`), `add/rm/status/ignore` (`docs/f3/worktree.md`). F4: `diff*` (`docs/f4/diff.md`) y `checkout/switch/restore/reset/branch` (`docs/f4/checkout.md`). F6: packfiles (`docs/f6/pack.md`).
- `tests/upstream/run.sh` dirige cada comando nuevo a ZiGit solo en los scripts de su área; el resto los prepara git.
- Totales de la última corrida en `LEDGER.md`.

## Gates F13 (integrados 2026-12-17)

- Wire: `credential-cache`, `send-pack` y `fetch-pack` sueltos con profundidad, `upload-archive`, `git-shell`, helpers remotos `ext::` y `fd::` (`fd::` se rechaza en Windows) (`docs/f13/wire.md`). Abierto: `stateless-connect`, import/export y marks de helpers; HTTP tonto, proxy, cookies y TLS configurable.
- Firma y revisión: firmar y verificar commits y tags (OpenPGP, SSH, X.509 según `gpg.format`), mailmap, hooks, `mergetool`/`difftool`, `request-pull` (`docs/f13/sign.md`). `sign-openpgp-ed25519` usa clave privada efímera con `gpg-agent --server` y verificación cruzada con git y GPG. Ed25519 se prueba como algoritmo de clave SSH y OpenPGP. Como git, ZiGit rechaza `-c gpg.format=ed25519`. ZiGit exige `VALIDSIG` tras `GOODSIG` en OpenPGP (`sign-status-truncated`, más estricto que git). `hooks.*` comprueba stdin y rechazo de `pre-push` en `push` y su omisión en `send-pack`. Firma privada X.509 sin demostrar aquí.
- Herramientas: `filter-branch`, `quiltimport`, `bugreport` con ZIP de diagnóstico, `imap-send` por túnel local (`docs/f13/tools.md`). Abierto: codificaciones raras, injertos y recorridos complejos limitados por ruta.
- TLS real: `zig build tls` clona por HTTPS contra un servidor local con CA propia y compara con git; `GIT_SSL_CAINFO`/`http.sslCAInfo`, `GIT_SSL_CAPATH`/`http.sslCAPath`, TLS 1.2 y 1.3, rechazo de CA ajena, nombre incorrecto y certificado caducado (`docs/f13/tls.md`). El cliente exige `close_notify` cuando el cierre delimita el cuerpo. `http.sslVerify=false` y cualquier valor de `GIT_SSL_NO_VERIFY` desactivan la verificación. Nuevas pruebas con sockets locales NOT_DEMONSTRATED. Quedan pendientes los almacenes de certificados de Windows y macOS.
- Totales de la última corrida en `LEDGER.md`.

## Gates F12 (integrados 2026-12-17)

- Red: SSH, `git://` (`daemon`), smart HTTP(S) cliente y `http-backend` CGI, `credential` fill/approve/reject con cadenas de helpers y `credential-store` (`docs/f12/net.md`). Abierto: HTTP tonto, proxy, cookies, TLS configurable, `credential-cache`, `fetch-pack`/`send-pack` sueltos.
- Fusiones: `rerere`, `range-diff`, estrategias `octopus`, `resolve`, `ours` y `subtree` (`docs/f12/merge2.md`). `merge-recursive*` y `merge-subtree` conservan las etapas de REUC anteriores al renombre. `merge-resolve` y `merge-octopus` dejan sin resolver los conflictos de permisos y de gitlinks. Con cambios locales, `merge-octopus` devuelve 128 si se bloquea el avance rápido y 2 si falla la siguiente cabeza (`tests/cases.d/mergecmds.sh`).
- `subtree split` reconoce padres compartidos de `git-subtree-mainline` y rechaza entradas duplicadas en la caché. Pruebas de prefijos inválidos, enlaces rotos o cíclicos, `subtree push` repetido y revisión explícita en `tests/cases.d/helpers.sh`.
- Submódulos: `submodule` (add, init, update, sync, foreach, summary, absorbgitdirs, set-branch...), recursión en clone/fetch/push locales, status y diff de submódulos (`docs/f12/sub.md`). Abierto: clones superficiales o parciales, trabajos en paralelo.
- Rendimiento y mantenimiento: cuenta de commits con commit-graph, MIDX con escritura y verificación, `maintenance`, `for-each-repo`, `pack-redundant`, `unpack-file`, caché de objetos por pack (`docs/f12/perf.md`). Las mediciones se hicieron con el disco saturado: no cuentan como mejora hasta repetirlas con la máquina tranquila.
- `push` respeta `push.default` (`simple` actúa como `current` con un remoto triangular; `current`, `nothing`, `matching`).
- Totales de la última corrida en `LEDGER.md`.

## Gates F11 (integrados 2026-12-17)

- Árboles de trabajo: `worktree` (add/list/lock/unlock/move/remove/repair/prune), `mv`, `clean`, `grep` con BRE/ERE propio, `sparse-checkout` (`docs/f11/tree.md`).
- Parches y correo: `apply` (binarios base85, `--3way`, `--reject`), `am`, `format-patch`, `mailsplit`, `mailinfo`, `interpret-trailers`, `stripspace`, `patch-id` (`docs/f11/patch.md`). Abierto: `format-patch --binary`, MIME, threading; `apply` no cambia archivo por directorio en un mismo lote.
- Historia: `blame`/`annotate`, `bisect` (incluido `run`), `notes`, `show-branch`, `cherry`, `fmt-merge-msg`, `merge-tree`, `mktag` (`docs/f11/hist.md`). `merge-tree --write-tree` calcula bases virtuales recursivas con dos revisiones por línea de comandos, incluso en cruces anidados (`mergecmds.tree-*`). Abierto: mailmap y userdiff en `blame`.
- Exportación: `archive` (tar, tgz, zip), `get-tar-commit-id`, `bundle` v2/v3, `fast-import`, `fast-export`, `replace`, `var`, `update-server-info`, `commit-graph write/verify` (`docs/f11/export.md`). Abierto: bytes comprimidos distintos de zlib (mismo contenido extraído), commit-graph partido y filtros Bloom, detección de renombres en `fast-export`.
- `tests/upstream/skips.txt` admite `tNNNN.M?` para skips que dependen del host (prerrequisitos como AUTOIDENT).
- Totales de la última corrida en `LEDGER.md`.

## Gates F10 (integrados 2026-12-17)

- Plumbing: `cat-file --batch`/`--batch-check`/`--batch-command` con formatos, `ls-tree` con `--format`, `for-each-ref` con formatos y filtros completos, `rev-parse` de t1500 (`docs/f10/plumbing.md`).
- CLI: opciones globales (`-C`, `-c`, `--git-dir`, `--work-tree`, variables `GIT_*`), alias, ayuda y `git <cmd> -h` en el stream que usa git, `init` con plantillas y `--shared`, `includeIf`, `remote`, `pull`, ramas de seguimiento, `safe.directory` (`docs/f10/cli.md`).
- Atributos: `.gitattributes`, `check-attr`, `text`/`eol`/`core.autocrlf`/`core.safecrlf`, `ident`, filtros `clean`/`smudge` por `/bin/sh` (sin protocolo de proceso largo), `diff`/`-diff`/`binary` (`docs/f10/attr.md`).
- Autoalojamiento: ZiGit clona y mantiene su propia historia y la valida con `git fsck --full --strict` (`zig build selfhost`); índice de pack en memoria; compila para x86_64-windows, aarch64-macos y aarch64-linux, binarios no ejecutados (`docs/f10/selfhost.md`).
- Abierto: medir clones grandes por red (uno local de 315 MB tardó más de 3 minutos); sigue siendo de 5 a 20 veces más lento que git en casi todo.
- Totales de la última corrida en `LEDGER.md`.

## Gates F8 y F9 (integrados 2026-12-17)

- F8: historia (rangos, filtros, formatos, show, tag, describe, name-rev, shortlog; `docs/f8/history.md`). F9: mantenimiento y stash (`docs/f9/maint.md`).
- Totales de la última corrida en `LEDGER.md`.

## Gates F5 y F7 (integrados 2026-12-17)

- F5: merge, cherry-pick, revert y rebase con sequencer y fallos inyectados (`docs/f5/merge.md`). F7: pkt-line, upload-pack/receive-pack y clientes locales (`docs/f7/transport.md`).
- Los fallos de fetch/push se numeran por proceso, porque strace cuenta `when=` por proceso traceado.
- Totales de la última corrida en `LEDGER.md`.
