# ZiGit

Same history. Different language.

ZiGit (CLI `zigit`) es una reimplementación de Git en Zig 0.16, sin dependencias. Es también un experimento: medir cuánta capacidad verificada de Git se obtiene por dólar de inferencia, con resultados negativos incluidos.

## Reglas

- Git C es solo el oráculo de pruebas, nunca el backend. Nada de libgit2.
- Una capacidad cuenta solo si la suite diferencial la prueba contra git (`CAPABILITIES.md`).
- Formatos según la documentación de git v2.43.0 (`Documentation/gitformat-*`), sin copiar código GPL.
- Licencia: por decidir antes de publicar.

## Uso

```sh
zig build                 # zig-out/bin/zigit
zig build test            # tests unitarios
zig build diff            # suite diferencial contra el git del sistema
bash tests/diff.sh zig-out/bin/zigit 'cat\.'   # solo los casos que coinciden
```

La suite corre cada caso dos veces en sandboxes nuevos, con `$G=git` y `$G=zigit`, con `LC_ALL=C`, `TZ=UTC`, identidad y fechas fijas y sin config global. Compara stdout, código de salida y el estado del `.git` (y stderr en los casos `exact`). Los casos `known` son divergencias documentadas; si una deja de divergir, la suite falla para que se actualice.

## Estado

Fase F1 (loose objects) cerrada: ver `CAPABILITIES.md`. El ledger de costo y esfuerzo está en `LEDGER.md`.
