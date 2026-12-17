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
