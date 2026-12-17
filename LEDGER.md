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
