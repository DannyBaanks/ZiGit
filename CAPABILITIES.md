# Capacidades

Oráculo: git 2.43.0. Suite: `tests/cases.sh` (100 casos que coinciden con git, 3 divergencias conocidas). Estados: **sí** (probado contra git), **parcial** (lo que falta está listado), **no**.

## Formato y almacenamiento

| Capacidad | Estado | Casos |
|---|---|---|
| Loose objects: `"<tipo> <tamaño>\0" + payload`, zlib | sí | `hash.*`, `write.*`, `cat.*` |
| SHA-1 y SHA-256 (`extensions.objectformat`) | sí | `*.sha256*` |
| Escritura atómica, archivo 0444, no reescribe objetos existentes | sí | `write.idempotent`, `write.object-is-readonly` |
| Lectura valida zlib, encabezado, tamaño y hash | sí, más estricto que git | `corrupt.*` |
| Tamaños frontera (0, 1, 32 KiB, 64 KiB, 1 MiB+1, 3 MB) | sí | `hash.sizes`, `write.sizes`, `cat.big` |
| Descubrir `.git` subiendo directorios, `$GIT_DIR` | sí | `write.from-subdir`, `write.git-dir-env` |
| `repositoryformatversion` 0/1, extensiones desconocidas rechazadas | parcial: sin casos de prueba de extensiones aún | |
| Packfiles, índice, refs, reflogs | no (F2, F6) | |

## Comandos

| Comando | Estado | Falta |
|---|---|---|
| `init` | parcial | sin hooks ni `info/exclude` de plantilla; no lee `init.defaultBranch` ni `$GIT_DIR`; sin `--template`, `--shared`, `--separate-git-dir`; no imprime el hint de rama por defecto |
| `hash-object` | parcial | `-t`, `-w`, `--stdin`, `--literally`, `--`; falta `--stdin-paths`, `--path`, `--no-filters` y filtros (CRLF, attributes). La validación tipo fsck cubre los casos probados, no todos los chequeos de fsck, y sus mensajes difieren |
| `cat-file` | parcial | `-t -s -e -p` y `<tipo> <objeto>` con pelado tag→objeto y commit→tree; nombres: hex completo o prefijo único de 4+ (sin importar mayúsculas). Falta `--batch*`, `--textconv`, `--filters`, `--allow-unknown-type`, revisiones (`HEAD`, `rama`, `x^{tree}`, `x:ruta`) |
| `mktree` | parcial | `--missing`; falta `-z` y `--batch` |
| `commit-tree` | parcial | `-p -m -F`, padres duplicados, limpieza de identidad, fechas crudas `<seg> <tz>` y `@<seg> <tz>`; falta `-S`/gpg, otros formatos de fecha, zona horaria local (sin fecha usa `+0000`), identidad desde `~/.gitconfig` o del sistema |

## Divergencias conocidas

- `cat-file` sobre un objeto cuyo contenido no coincide con su nombre: git lo imprime; zigit falla (`corrupt.hash-mismatch`).
- Encabezado que declara más bytes de los que hay: git imprime lo que hay y sale con 0; zigit falla (`corrupt.size-too-big`).
- Contenido más largo de lo que declara el encabezado: git imprime todo y sale con 0; zigit falla (`corrupt.trailing-garbage`).
- Mensajes de uso (exit 129) y de fsck en `hash-object` difieren en el texto; los casos `exit` solo comparan código, stdout y estado.

## Pendiente del primer gate

- Fuzzing del lector de objetos y fault injection (disco lleno, rename fallido).
- Prefijos ambiguos: el código existe, falta un fixture determinista con dos objetos que compartan prefijo.
- Pruebas upstream de git (`t/t1006-cat-file.sh`, `t/t1007-hash-object.sh`) con skips registrados.
