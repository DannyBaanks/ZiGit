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
