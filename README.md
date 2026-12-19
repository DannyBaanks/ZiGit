<div align="center">

<img src="docs/assets/hero.png" alt="ZiGit: Git reimplementado en Zig 0.16, verificado contra git" width="100%">

<h1>ZiGit</h1>

<p><strong>Same history. Different language.</strong><br>
Git reimplementado en Zig 0.16, sin dependencias, con cada capacidad probada contra git.<br>
<sub>Es también un experimento: medir cuánta capacidad verificada de Git sale por dólar de inferencia, con los resultados negativos incluidos.</sub></p>

<p>
<img alt="Zig 0.16" src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square">
<img alt="Oráculo git 2.43.0" src="https://img.shields.io/badge/or%C3%A1culo-git%202.43.0-3DD9B4?style=flat-square">
<img alt="Dependencias: ninguna" src="https://img.shields.io/badge/dependencias-ninguna-555?style=flat-square">
<img alt="Plataformas" src="https://img.shields.io/badge/plataformas-linux%20%C2%B7%20macos%20%C2%B7%20windows-555?style=flat-square">
<a href="LICENSE"><img alt="Licencia Apache-2.0" src="https://img.shields.io/badge/licencia-Apache--2.0-555?style=flat-square"></a>
</p>

<p>
<a href="#inicio-rápido">Inicio rápido</a> &middot;
<a href="#cómo-se-verifica">Cómo se verifica</a> &middot;
<a href="#estado">Estado</a> &middot;
<a href="#qué-ya-hace">Qué hace y qué no</a> &middot;
<a href="#guías">Guías</a> &middot;
<a href="CAPABILITIES.md">Capacidades</a> &middot;
<a href="LEDGER.md">Ledger</a>
</p>

</div>

<table>
<tr>
<td width="33.3%" valign="top">

**01 &middot; Git sin dependencias**

Un solo binario de Zig. No enlaza libgit2 y nunca llama a git. Objetos, packs, refs, índice, merge, rebase, submódulos y transporte (`git://`, SSH, smart HTTP) están escritos desde cero, siguiendo la documentación de formatos de git y sin copiar código GPL.

</td>
<td width="33.3%" valign="top">

**02 &middot; Capacidad verificada contra git**

Una capacidad solo cuenta si la prueba git. Cada caso corre dos veces, con `git` y con `zigit`, y se comparan stdout, el código de salida y el `.git` resultante. Encima van los tests oficiales de git 2.43, fallos de disco inyectados y fuzzing del lector de objetos.

</td>
<td width="33.3%" valign="top">

**03 &middot; Costo por capacidad**

El trabajo lo hacen agentes en paralelo coordinados por fases. [`LEDGER.md`](LEDGER.md) anota los tokens de cada worker, qué se rompió al integrar y qué quedó sin verificar. Lo que no se pudo medir se marca como no medido.

</td>
</tr>
</table>

<table>
<tr>
<td align="center" width="33.3%">
<img src="docs/assets/screen-selfhost.png" alt="zigit clona su propio repositorio y git fsck lo acepta"><br>
<strong>Se clona a sí mismo</strong><br>
<sub>ZiGit clona su repositorio y <code>git fsck --full --strict</code> acepta lo que escribió.</sub>
</td>
<td align="center" width="33.3%">
<img src="docs/assets/screen-gates.png" alt="Compuertas diff, faults, fuzz y selfhost en verde"><br>
<strong>Compuertas</strong><br>
<sub>Suite diferencial, fallos inyectados, fuzz contra git y autoalojamiento.</sub>
</td>
<td align="center" width="33.3%">
<img src="docs/assets/screen-upstream.png" alt="Tests oficiales de git 2.43.0 contra ZiGit"><br>
<strong>Tests oficiales de git</strong><br>
<sub>Scripts sin modificar de git 2.43.0 con ZiGit en el lugar de git.</sub>
</td>
</tr>
</table>

<sub>Las tres pantallas son salidas reales de la corrida del 2026-12-17 sobre <code>8afc399</code>, en una terminal renderizada. Se recortaron líneas largas y se marcaron con <code>…</code>; la ruta local se sustituyó por <code>~/src</code>.</sub>

## Inicio rápido

Hace falta [Zig 0.16.0](https://ziglang.org/download/). No hay nada más que instalar.

```sh
git clone https://github.com/DannyBaanks/ZiGit.git
cd ZiGit
zig build -Doptimize=ReleaseSafe       # zig-out/bin/zigit
./zig-out/bin/zigit --version
```

`zigit` acepta los mismos comandos y opciones que `git`: `zigit status`, `zigit log --oneline`, `zigit clone <url>`, etc.

| Objetivo | Comando |
|---|---|
| Binario de desarrollo | `zig build` |
| Binario pequeño | `zig build -Doptimize=ReleaseSmall` |
| Binario que se copiará a otra máquina | `zig build -Doptimize=ReleaseSafe -Dcpu=baseline` |
| Windows x86_64 | `zig build -Dtarget=x86_64-windows` |
| macOS Apple Silicon | `zig build -Dtarget=aarch64-macos` |
| Linux ARM64 | `zig build -Dtarget=aarch64-linux` |

Los binarios de Windows y macOS se compilan en cada fase, pero las suites solo se corren en Linux. Por defecto Zig compila para la CPU de la máquina que compila: un binario copiado a otra CPU puede ejecutar instrucciones que no tiene (en CI pasó con runners AMD EPYC, y las pruebas iban ~100 veces más lentas). Usa `-Dcpu=baseline` para binarios que vayas a mover.

## Cómo se verifica

| Paso | Qué prueba | Requiere |
|---|---|---|
| `zig build test` | Tests unitarios | Zig |
| `zig build diff` | Cada caso de `tests/cases.d/` con `$G=git` y `$G=zigit` en sandboxes nuevos; compara stdout, código de salida, el estado del `.git` y, en los casos `exact`, stderr | git en el PATH |
| `zig build faults` | Escrituras de objetos, refs, índice y transporte bajo `ENOSPC`/`EIO` inyectados en llamadas al sistema | `strace` |
| `zig build upstream` | Scripts oficiales de git 2.43.0 sin modificar, con ZiGit en lugar de git en los comandos de cada área | git 2.43.0 compilado |
| `zig build selfhost` | ZiGit clona, reempaqueta y mantiene su propia historia; `git fsck --full --strict` la revisa | git |
| `python3 tests/fuzz_git_fast.py zig-out/bin/zigit 10000 <semilla> 4` | Objetos corruptos o aleatorios leídos por ZiGit y por git, con 4 procesos en paralelo y los mismos veredictos que `tests/fuzz_git.py` (serial) | Python 3, git |
| `zig build tls` | Clones HTTPS contra un servidor local con CA propia, comparados con git | Python 3, git |

Cada caso se ejecuta con `LC_ALL=C`, `TZ=UTC`, identidad y fechas fijas y sin configuración global. Los casos `known` son divergencias documentadas: si una deja de divergir, la suite falla para que se actualice.

## Estado

Última corrida completa de las compuertas: commit `59b4c195`, 2026-12-18, Linux x86_64. Cifras copiadas de los logs de esa corrida; el historial completo está en [`LEDGER.md`](LEDGER.md).

| Compuerta | Resultado |
|---|---|
| Suite diferencial | 1857 pasan, 1 falla, 9 divergencias conocidas. El fallo (`http.tls-client-cert`) es un timeout bajo carga: aislado pasa 3 de 3 veces |
| Fallos inyectados | 506 pasan, 0 fallan |
| Tests oficiales de git 2.43.0 | 258 de 999 scripts; 11417 tests pasan, 0 fallan, 2488 saltados con motivo |
| Fuzz contra git | 3 semillas x 10000 entradas (30000 comprobaciones cada una), 0 bugs |
| Autoalojamiento | PASS (repack + `git fsck --full --strict`) |
| TLS contra servidor local con CA propia | 10 casos, mismo resultado que git (incluida la conexión por IP con `IP:` SAN) |
| Compilación cruzada | x86_64-windows, aarch64-macos y aarch64-linux compilan |

El workflow [`fuzz-10m`](.github/workflows/fuzz-10m.yml) repite el fuzz en GitHub Actions con 10 millones de entradas (100 tandas de 100 000, 3 comprobaciones por entrada) y falla ante cualquier bug, timeout o total incorrecto. Sus resultados están en la pestaña Actions; este README no copia cifras de una corrida que no ha terminado.

### Qué ya hace

ZiGit reconoce los 155 comandos de la instalación de git 2.43.0 usada como oráculo (medido corriendo `zigit <cmd> -h` con cada nombre de `git --list-cmds=main,nohelpers`). "Reconoce" significa que el comando existe y responde; la paridad de cada opción se mide con las suites de arriba, y cada capacidad parcial figura como tal en [`CAPABILITIES.md`](CAPABILITIES.md).

- **Almacenamiento:** objetos sueltos y packs (lectura y escritura), SHA-1 y SHA-256, refs con reflog, índice v2 a v4, `gc`, `repack`, `fsck`, MIDX, commit-graph.
- **Árbol de trabajo e historia:** `add`, `commit`, `status`, `checkout`, `switch`, `restore`, `reset`, `worktree`, `sparse-checkout`, `log`, `blame`, `bisect`, `describe`, `notes`, `stash`.
- **Integración:** `merge` (ort, octopus, resolve, ours, subtree), `rebase`, `cherry-pick`, `revert`, `rerere`.
- **Parches y exportación:** `diff`, `apply`, `am`, `format-patch`, `archive`, `bundle`, `fast-import`, `fast-export`.
- **Red:** `clone`, `fetch`, `pull`, `push` (con `push.default`) por ruta local, `git://`, SSH y HTTP(S) inteligente; `daemon`, `http-backend`, `upload-pack`, `receive-pack`, `send-pack`, `fetch-pack`, `upload-archive`, `git-shell`, helpers `ext::` y `fd::`.
- **Credenciales y firma:** `credential` con `credential-store` y `credential-cache`; firmar y verificar commits y tags (OpenPGP, SSH, X.509 según `gpg.format`); `mailmap`, hooks, `mergetool`, `difftool`, `request-pull`. Como en git, `push` entrega las refs a `pre-push` y respeta el rechazo. El comando directo `send-pack` omite el hook.
- **Submódulos y herramientas:** `submodule` con recursión, `filter-branch`, `quiltimport`, `bugreport`, `imap-send`.
- **HTTPS con CA propia:** `GIT_SSL_CAINFO`, `http.sslCAInfo`, `GIT_SSL_CAPATH`, `http.sslCAPath`, TLS 1.2 y 1.3; rechaza CA ajena, nombre incorrecto y certificado caducado igual que git.

### Qué aún no hace

- **`instaweb`:** corre el script `git-instaweb` que trae la instalación de git, con cada `git` que llama atendido por ZiGit; `rev-parse --parseopt` coincide con git en 160 combinaciones de opciones. Solo se probaron las salidas de error y de uso, porque en esta máquina no hay servidor web (`lighttpd`, `apache2`, etc.) ni `gitweb` configurado: arrancar de verdad un servidor es NOT_DEMONSTRATED. Necesita `perl` y el script instalado en `GIT_EXEC_PATH`.
- **Comandos ausentes:** ninguno de los 155. Tampoco hay puentes con svn, cvs ni p4, interfaces gráficas ni `send-email`, que además dependen de perl o tcl.
- **Red:** HTTP tonto, proxy `http://`, cookies y TLS configurable tienen casos diferenciales en `tests/cases.d/http.sh`. Los alternates requieren `http.followRedirects=true`. ZiGit avisa al cambiar de origen y aísla credenciales, cabeceras adicionales y cookies. Rechaza CRLF en cabeceras y descarta controles en cookies. Un puerto inválido en `NO_PROXY` no excluye al host y un `LOCK` con 423 detiene `http-push`. En HTTPS exige `close_notify` para cuerpos delimitados por cierre. Como en git 2.43, `http.sslVerify=false` o definir `GIT_SSL_NO_VERIFY` (incluso vacío o `0`) desactiva la verificación. Los proxies `https://` siguen sin soporte. Nuevos casos con sockets locales y diferencias conocidas en [TLS](docs/f13/tls.md).
- **Firmas:** firmar y verificar commits y tags con una clave Ed25519 efímera, con verificación cruzada contra GPG real, tiene casos diferenciales; la firma a través del ejecutable `gpg` con su agente convencional es NOT_DEMONSTRATED (el sandbox del worker bloqueó el socket). ZiGit exige `VALIDSIG` tras `GOODSIG`, más estricto que git (ver divergencias conocidas).
- **Fusión:** `merge-recursive*`, `merge-resolve`, `merge-octopus` y `merge-subtree` existen como comandos y REUC se escribe y se lee igual que git (`tests/cases.d/mergecmds.sh`). `merge-tree --write-tree` sigue sin bases virtuales para historias en cruz: 5 casos quedan como divergencias conocidas. Una auditoría independiente marca como abiertos: REUC incompleto tras renames fusionados automáticamente, cambios de modo de `theirs` perdidos en `merge-resolve`/`merge-octopus` y un código de salida distinto en `merge-octopus` con árbol sucio.
- **Mantenimiento y escala:** hay bitmaps (`repack -b`, `rev-list --use-bitmap-index`), cruft packs (`gc --cruft`) y clones superficiales de submódulos con casos diferenciales (`tests/cases.d/scale.sh`). Abiertos según la auditoría: faltan comprobaciones de límites en la lectura de bitmaps, `gc --cruft` con `--prune=never` debilita la guarda de borrado de packs, y `subtree split` con `git-subtree-mainline` puede corromper su mapa. El tope de 256 MiB del README anterior no se reprodujo: un clon local de 315 MB terminó bien con `fsck` limpio, pero tardó más de 3 minutos; no se midió por red ni contra git.
- **Plataformas:** Windows y macOS compilan pero sus suites no se han ejecutado.
- **Rendimiento:** en casi todo sigue siendo más lento que git (de 5 a 20 veces según la fase 10). Las mediciones de la fase 12 se tomaron con el disco saturado y no cuentan como mejora.

### Dónde es más estricto que git

En estos casos ZiGit rechaza un objeto que git acepta. Es deliberado, no un fallo, y está documentado para que cualquier diferencia nueva se note:

| Caso | git | ZiGit |
|---|---|---|
| Objeto cuyo contenido no coincide con su nombre (hash) | lo imprime | falla (`corrupt.hash-mismatch`) |
| Encabezado que declara más bytes de los que hay, o contenido más largo de lo declarado | imprime lo que hay y sale con 0 | falla (`corrupt.size-too-big`, `corrupt.trailing-garbage`) |
| Bytes después del stream zlib | no mira más allá en blobs | los rechaza en todos los tipos (`corrupt.zlib-trailing-blob`) |
| Verificador OpenPGP que sale con 0 y emite `NEWSIG` y `GOODSIG` sin `VALIDSIG` | acepta la firma | exige también `VALIDSIG` con huella (`sign-status-truncated`) |

Además, la lectura valida el zlib completo (FCHECK, adler32), el encabezado, el tamaño y el hash. En el fuzz, entre el 9 % y el 10 % de las comprobaciones caen en estas tres clases (2756, 2866 y 2768 de 30000 en las semillas 1, 2 y 3) y el resto da el mismo resultado que git. Esas comprobaciones se cuentan como "más estrictas", no como coincidencias; un rechazo con un error distinto de los tres documentados se cuenta como bug. Aparte, `commit-tree` sin fecha explícita usa la zona `+0000` donde git usa la zona local. `-t` y `-s` leen solo el encabezado, como git, y por eso no ven la corrupción posterior.

<a id="guías"></a>

<details open>
<summary><strong>Compilar y correr las pruebas</strong></summary>

```sh
zig build test
zig build diff
bash tests/diff.sh zig-out/bin/zigit 'transport\.push'   # solo los casos que coinciden
zig build faults                                          # necesita strace
zig build selfhost
```

Los tests oficiales necesitan un árbol de git 2.43.0 compilado, con sus plantillas y `t/helper/test-tool`. Por defecto se busca en `$HOME/.cache/zigit-upstream/git-2.43.0`:

```sh
curl -LO https://www.kernel.org/pub/software/scm/git/git-2.43.0.tar.xz
echo '5446603e73d911781d259e565750dcd277a42836c8e392cac91cf137aa9b76ec  git-2.43.0.tar.xz' | sha256sum -c
mkdir -p "$HOME/.cache/zigit-upstream" && tar -xJf git-2.43.0.tar.xz -C "$HOME/.cache/zigit-upstream"
make -C "$HOME/.cache/zigit-upstream/git-2.43.0" -j"$(nproc)" all
zig build upstream                       # o: zig build upstream -- /otra/ruta/git-2.43.0
```

`tests/upstream/run.sh` pone un `git` envoltorio en el PATH: los comandos del área de cada script van a ZiGit y el resto los resuelve el git compilado. Cada test saltado tiene su motivo en [`tests/upstream/skips.txt`](tests/upstream/skips.txt). Un salto que no esté en la lista hace fallar la corrida, igual que uno listado que ya no ocurra.

</details>

<details>
<summary><strong>Qué cubre</strong></summary>

| Área | Comandos | Detalle |
|---|---|---|
| Objetos y packs | `hash-object`, `cat-file --batch*`, `pack-objects`, `index-pack`, `verify-pack`, `repack`, `gc`, `fsck`, `multi-pack-index`, `commit-graph` | `docs/f6`, `docs/f12/perf.md` |
| Refs, config e índice | `update-ref`, `for-each-ref`, `config`, `update-index`, `ls-files`, `read-tree`, `write-tree` | `docs/f2`, `docs/f3` |
| Árbol de trabajo | `add`, `rm`, `mv`, `status`, `clean`, `checkout`, `switch`, `restore`, `reset`, `worktree`, `sparse-checkout`, atributos y filtros | `docs/f3`, `docs/f4`, `docs/f10`, `docs/f11` |
| Historia | `log`, `show`, `rev-list`, `blame`, `bisect`, `describe`, `shortlog`, `notes`, `range-diff` | `docs/f8`, `docs/f11`, `docs/f12` |
| Integración | `merge` (estrategias ort, octopus, resolve, ours y subtree), `rebase`, `cherry-pick`, `revert`, `rerere`, `stash` | `docs/f5`, `docs/f9`, `docs/f12/merge2.md` |
| Parches | `diff`, `apply`, `am`, `format-patch`, `patch-id`, `interpret-trailers` | `docs/f4`, `docs/f11` |
| Red | `clone`, `fetch`, `pull`, `push`, `ls-remote`, `daemon`, `http-backend`, `upload-pack`, `receive-pack`, `send-pack`, `fetch-pack`, `upload-archive`, `git-shell`, `credential` (store y cache) | `docs/f7`, `docs/f12/net.md`, `docs/f13/wire.md`, `docs/f13/tls.md` |
| Firma y revisión | firmar y verificar commits y tags, `mailmap`, `mergetool`, `difftool`, `request-pull` | `docs/f13/sign.md` |
| Herramientas | `filter-branch`, `quiltimport`, `bugreport`, `imap-send` | `docs/f13/tools.md` |
| Submódulos | `submodule` y recursión en clone, fetch, push, status y diff | `docs/f12/sub.md` |
| Exportación | `archive`, `bundle`, `fast-import`, `fast-export`, `replace` | `docs/f11` |

La lista completa, con lo parcial y lo que falta, está en [`CAPABILITIES.md`](CAPABILITIES.md).

</details>

<details>
<summary><strong>Arquitectura</strong></summary>

<img src="docs/assets/architecture.png" alt="Capas de ZiGit y frontera de verificación" width="100%">

| Ruta | Contenido |
|---|---|
| `src/main.zig`, `src/cli_*.zig` | Entrada, opciones globales, alias, ayuda |
| `src/cmd_*.zig` | Un archivo por familia de comandos |
| `src/object.zig`, `src/pack*.zig`, `src/midx*.zig` | Objetos sueltos, packs, deltas, índices multipack |
| `src/refs*.zig`, `src/index.zig`, `src/config*.zig` | Refs y reflog, índice, configuración |
| `src/merge*.zig`, `src/sequencer*.zig` | Fusiones y secuenciador (rebase, cherry-pick, revert) |
| `src/transport.zig`, `src/net*.zig`, `src/pktline.zig` | Protocolo de git v0 a v2, `git://`, SSH, HTTP |
| `src/vendor/flate/` | Inflador zlib de la biblioteca estándar de Zig (MIT) con arreglos |
| `tests/cases.d/` | Casos de la suite diferencial, por área |
| `tests/upstream/` | Runner de los tests oficiales, lista de saltos y reporte |
| `docs/fN/` | Alcance, reproducciones y límites de cada fase |

</details>

<details>
<summary><strong>Matriz de evidencia</strong></summary>

| Afirmación | Estado | Evidencia |
|---|---|---|
| Lo que escribe ZiGit es un repositorio válido para git | DEMONSTRATED | `zig build selfhost`, `git fsck --full --strict` |
| Los comandos cubiertos se comportan como git 2.43 | DEMONSTRATED en los casos y scripts listados | `zig build diff`, `zig build upstream` |
| Las escrituras sobreviven a disco lleno y a errores de E/S | DEMONSTRATED en Linux, en los casos de `tests/faults.sh` | `zig build faults` |
| El lector de objetos no acepta lo que git rechaza | DEMONSTRATED, con clases más estrictas documentadas | `tests/fuzz_git_fast.py`, `CAPABILITIES.md` |
| Funciona en Windows y macOS | NOT_DEMONSTRATED: compila, no se ejecutó | compilación cruzada |
| HTTPS con CA propia, TLS 1.2 y 1.3, rechazo de certificados malos | DEMONSTRATED contra un servidor local, 10 casos | `zig build tls`, `docs/f13/tls.md` |
| Certificados de cliente y proxy HTTPS (`CONNECT`) | Casos diferenciales `http.tls-client-cert` y `http.proxy-https-connect`, que comparan solo el código de salida | `tests/cases.d/http.sh` |
| Servidores HTTPS externos distintos de GitHub | NOT_DEMONSTRATED | `docs/f13/tls.md` |
| Rendimiento comparable a git | NOT_DEMONSTRATED: sigue siendo más lento | `docs/f12/perf.md` |

</details>

<details>
<summary><strong>Problemas frecuentes</strong></summary>

| Síntoma | Causa | Solución |
|---|---|---|
| `faults: strace not found, skipped` | `zig build faults` usa `strace` para inyectar fallos | Instala `strace` o usa `ZIGIT_FAULT_INJECTOR` (ver `tests/faults.sh`) |
| `zig build upstream` termina con `Usage:` | No encuentra git 2.43.0 compilado | Compílalo como arriba o pasa la ruta tras `--` |
| `Unlisted skip` o `Unused skip` en upstream | Un test se saltó sin estar en `skips.txt`, o uno listado ya no se salta | Actualiza `skips.txt`; si depende del host, márcalo `tNNNN.M?` |
| Casos de red saltados (`loopback sockets forbidden`) | El sandbox prohíbe sockets locales | Córrelos fuera del sandbox |
| Zona `+0000` en commits sin fecha explícita | ZiGit usa `+0000` donde git usa la zona local | Divergencia conocida, anotada en `CAPABILITIES.md` |

</details>

## Alcance y licencia

- git 2.43.0 es solo el oráculo de las pruebas, nunca el backend.
- Los formatos siguen la documentación de git v2.43.0 (`Documentation/gitformat-*`); no se copió código GPL.
- ZiGit no es un reemplazo de git listo para producción. Úsalo sobre copias de tus repositorios.
- Licencia [Apache-2.0](LICENSE). `src/vendor/flate/` es código de la biblioteca estándar de Zig bajo MIT, con su `LICENSE`.

<div align="center">
<sub><a href="CAPABILITIES.md">Capacidades</a> &middot; <a href="LEDGER.md">Ledger</a> &middot; <a href="tests/upstream/REPORT.md">Reporte upstream</a> &middot; <a href="LICENSE">Licencia</a></sub>
</div>
