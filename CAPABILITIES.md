# Capacidades

Oráculo: git 2.43.0. Suite: `tests/cases.sh` (`zig build diff`). Además: `zig build faults` (escrituras bajo fallos inyectados con strace), `zig build upstream` (t1006/t1007 de git 2.43.0), `zig build fuzz` y `tests/fuzz_git.py` (lector contra git). Los conteos salen de cada corrida; la última está en `LEDGER.md`. Estados: **sí** (probado contra git), **parcial** (lo que falta está listado), **no**.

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
| `repositoryformatversion` 0/1, extensiones desconocidas rechazadas | parcial: sin casos de prueba de extensiones aún | |
| Packfiles, índice, refs, reflogs | no (F2, F6) | |

## Comandos

| Comando | Estado | Falta |
|---|---|---|
| `init` | parcial | sin hooks ni `info/exclude` de plantilla; no lee `init.defaultBranch` ni `$GIT_DIR`; sin `--template`, `--shared`, `--separate-git-dir`; no imprime el hint de rama por defecto |
| `hash-object` | parcial | `-t`, `-w`, `--stdin` (una sola vez), `--literally` (tipos arbitrarios, también largos), `--`; falta `--stdin-paths`, `--path`, `--no-filters` y filtros (CRLF, attributes). La validación tipo fsck cubre los casos probados, no todos los chequeos de fsck, y sus mensajes difieren salvo los de árboles (corto, modo, nombre vacío, `duplicateEntries`) |
| `cat-file` | parcial | `-t -s -e -p` (modos incompatibles y argumentos de más dan 129 como git; `-e` no lee el encabezado; tipos desconocidos y encabezados de más de 32 bytes fallan con el mensaje de git) y `<tipo> <objeto>` con pelado tag→objeto y commit→tree; nombres: hex completo o prefijo único de 4+ (sin importar mayúsculas); prefijo ambiguo falla como git, también en `commit-tree -p` (`cat.ambiguous-*`, `commit.ambiguous-*`). Falta `--batch*`, `--textconv`, `--filters`, `--allow-unknown-type`, revisiones (`HEAD`, `rama`, `x^{tree}`, `x:ruta`) |
| `mktree` | parcial | `--missing`; falta `-z` y `--batch` |
| `commit-tree` | parcial | `-p -m -F`, padres duplicados, limpieza de identidad, fechas crudas `<seg> <tz>` y `@<seg> <tz>`; falta `-S`/gpg, otros formatos de fecha, zona horaria local (sin fecha usa `+0000`), identidad desde `~/.gitconfig` o del sistema |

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
