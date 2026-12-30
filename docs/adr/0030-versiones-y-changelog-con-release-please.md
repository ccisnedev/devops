# ADR 0030: La versión y el CHANGELOG de macss-devops los genera Release Please

**Estado:** Propuesto (2026-12-29)

**Relacionada con:** issue #69 (CI obligatorio en cada PR), ADR 0012 (las deprecaciones fallan y
salen en releases de ruptura).

## Contexto

Hasta 10.9.2, cada PR que tocaba `code/powershell` subía `ModuleVersion` en `macss-devops.psd1` y
escribía su sección en `code/powershell/CHANGELOG.md`. Dos chequeos lo exigían: uno en `ci.yml`,
contra la rama base, y otro en `publish-macss-devops.yml`, contra el commit anterior. Y
`publish-macss-devops.yml` publicaba en PSGallery en cada push a `main` que tocara
`code/powershell`.

Eso tenía tres costos:

- **Cada PR era un release.** Una serie de ruptura de cinco PR, cada una con su `!`, daría cinco
  versiones mayores seguidas. Quien actualiza tendría que leer cinco migraciones en vez de una.
- **Conflictos entre PR paralelas.** Dos PR abiertas a la vez tocan la misma línea del `.psd1` y la
  misma cabecera del CHANGELOG. La segunda en fusionarse tiene que volver a subir la versión.
- **La versión, la fecha y el texto se escriben a mano por separado** y se pueden desfasar.

Los otros repositorios públicos del mismo responsable (por ejemplo `ccisnedev/modular_api`) ya
resuelven esto con Release Please: la versión sale de los títulos Conventional Commits de las PR
fusionadas, y se publica solo al fusionar una PR de release.

## Decisión

1. **Release Please con configuración de manifiesto y un solo paquete.** `release-please-config.json`
   declara el paquete `code/powershell`, `release-type: simple`, componente `macss-devops`, y
   `.release-please-manifest.json` guarda su última versión publicada. Las etiquetas son
   `macss-devops-v<versión>` (`include-component-in-tag`, `tag-separator: "-"`), como en los otros
   repositorios, y dejan lugar para un segundo artefacto. Release Please asigna cada commit al
   paquete según las rutas que toca: un commit que solo cambia `docs/` o `.github/` no cuenta para el
   release, igual que el filtro `paths: code/powershell/**` que había.
2. **`ModuleVersion` la actualiza el updater `generic`.** La línea lleva la marca
   `# x-release-please-version`, y el updater reemplaza en ella la primera versión `X.Y.Z`, sin tocar
   el resto del archivo. Para PowerShell la marca es un comentario: `Import-PowerShellDataFile` y
   `Test-ModuleManifest` leen el manifiesto igual. El `.psd1` sigue en LF y sin BOM.
3. **Se publica solo al crear un release.** `release-please.yml` corre en cada push a `main`. Si no
   hay release, solo actualiza la PR de release. Cuando se fusiona esa PR, Release Please crea la
   etiqueta y el release de GitHub, y el job `publish` llama a `publish-macss-devops.yml`
   (`workflow_call`) con la versión. Ese workflow hace checkout de la etiqueta, comprueba que
   `ModuleVersion` sea la versión del release, corre Pester y publica solo si PSGallery todavía no
   tiene esa versión. Por eso reintentarlo no publica dos veces. `workflow_dispatch` con la versión
   sirve para reintentar a mano una versión ya etiquetada.
4. **Ninguna PR sube la versión ni escribe el CHANGELOG.** Se eliminan los dos chequeos de subida de
   versión. `ReleaseVersionParity.Tests.ps1`, dentro del check `Pester`, comprueba que `ModuleVersion`
   sea la versión de `.release-please-manifest.json` y que la marca esté en esa línea y solo en ella.
   Una PR que edita la versión a mano o borra la marca falla. La PR de release pasa, porque Release
   Please escribe los dos archivos en el mismo commit.
5. **Los títulos de las PR son Conventional Commits, en inglés.** Las PR se fusionan solo con squash,
   el título del commit es el título de la PR y el cuerpo son los mensajes de sus commits. Así el
   título es el commit que lee Release Please, y los pies `BREAKING CHANGE:` y `Release-As:` de los
   commits de la rama llegan a `main`. `pr-title.yml` rechaza un título que Release Please no puede
   leer: ese título no entraría al CHANGELOG ni dispararía un release. `fix:` sube el parche, `feat:`
   la menor, y `!` o un pie `BREAKING CHANGE:` la mayor. `docs:`, `ci:`, `test:`, `chore:` y
   similares no disparan un release por sí solos.
6. **El CHANGELOG histórico se conserva.** Release Please inserta cada entrada nueva antes del primer
   encabezado de versión, así que todo lo que va de `10.9.2` hacia abajo queda tal cual. Las
   entradas nuevas son una línea por PR, con su título y su enlace. El detalle va en la descripción
   de la PR y en las ADR. Una release de ruptura lleva además una guía de migración en un documento
   propio, en castellano, enlazada desde la descripción de cada PR de la serie. Para corregir la línea
   de una PR ya fusionada se usa `BEGIN_COMMIT_OVERRIDE … END_COMMIT_OVERRIDE` en su descripción, sin
   tocar la historia.
7. **Token propio.** Release Please usa el secreto `RELEASE_PLEASE_TOKEN`: un token fine-grained
   limitado a este repositorio, con `Contents` y `Pull requests` en lectura y escritura. Con
   `GITHUB_TOKEN`, GitHub no corre CI en la PR que abre ese token, así que los checks requeridos de
   la PR de release no reportarían. Además, en este repositorio Actions no puede crear PR. Si falta el
   secreto, `release-please.yml` falla con un mensaje que lo dice.
8. **Arranque en 10.9.2.** El manifiesto empieza en `10.9.2`, la última versión publicada con el
   proceso anterior, desde el commit `ea510c2`. Se usan dos anclas que llevan al mismo rango de
   commits:
   - **La etiqueta `macss-devops-v10.9.2` sobre `ea510c2`**, creada a mano antes de fusionar esta
     decisión. Release Please no encuentra un release de GitHub para 10.9.2, busca la etiqueta
     esperada y toma ese commit como el último release. Con la etiqueta, el enlace de comparación del
     primer encabezado generado (`compare/macss-devops-v10.9.2...`) funciona.
   - **`bootstrap-sha: ea510c2…`** en la configuración, como red: solo se usa si Release Please no
     encuentra ni el release ni la etiqueta, y junta los commits posteriores a ese SHA. Una vez que
     existe el primer release se ignora, y se puede quitar en cualquier PR posterior.

   No se usa `last-release-sha`, porque nunca se ignora y habría que acordarse de quitarlo.
9. **La PR de release no es borrador.** No se configura `draft-pull-request`.

### Una serie de ruptura sale en una sola versión mayor

Cada PR de la serie se titula `feat(powershell)!: …` (o lleva un pie `BREAKING CHANGE:`) y no toca
`ModuleVersion` ni el CHANGELOG. Release Please calcula la próxima versión desde el último release
con el salto más grande de todos los commits pendientes. Así, desde 10.x.y, uno o cinco `!` mezclados
con `feat` y `fix` dan la misma 11.0.0. La PR de release se abre con la primera PR de la serie y se
actualiza en cada push a `main`, siempre con 11.0.0. Cada `!` suma su línea en la sección de cambios
de ruptura.

**Mientras dure la serie, nadie fusiona la PR de release.** Si se fusiona a mitad de camino, sale una
11.0.0 incompleta, y la siguiente PR con `!` produce 12.0.0. Como la PR de release no es borrador,
esta regla depende de las personas: el título de la PR de release muestra la versión mayor, y quien
la fusione tiene que saber que la serie terminó.

Entre un merge y otro, `main` lleva código de ruptura sin publicar. Quien instala desde PSGallery no
lo ve hasta que se fusiona la PR de release. Quien importa `code/powershell` desde un clon ve un
estado intermedio.

### Un parche 10.x durante la serie

Mientras la serie esté a medias, un `fix:` que se fusione en `main` sale recién con la 11.0.0: desde
`main` no hay 10.x. Si hiciera falta un parche 10.x antes, en ese momento:

1. Se crea la rama `10.x` desde la etiqueta de la última 10.x publicada
   (`git switch -c 10.x macss-devops-v10.<y>.<z>` y `git push origin 10.x`).
2. La primera PR contra `10.x` prepara la rama. Si la etiqueta es anterior a esta decisión, trae los
   archivos de Release Please con un cherry-pick del commit que la adoptó. Además, en el
   `release-please.yml` de esa rama, cambia `on.push.branches` a `[10.x]` y le pasa
   `target-branch: 10.x` a la action, y agrega `10.x` a `pull_request.branches` de `ci.yml` para que
   Pester corra en las PR contra esa rama. Un push corre el workflow tal como está en la rama
   empujada, así que `main` no cambia.
3. El `fix:` se fusiona en `10.x`. Release Please abre una PR de release contra `10.x` con la
   10.<y>.<z+1>, y al fusionarla se publica igual que desde `main`. El mismo arreglo se lleva a
   `main` en su propia PR, para que salga también en 11.0.0.

Hoy no se configura nada de esto: se paga solo si aparece la urgencia.

## Consecuencias

- Una PR de funcionalidad ya no publica. Publicar es una decisión explícita: fusionar la PR de
  release.
- Las PR paralelas dejan de chocar en el `.psd1` y en el CHANGELOG.
- Una PR que solo toca `code/skills/SKILL.md` no dispara un release, aunque ese archivo se empaqueta
  con el módulo. Es lo mismo que pasaba con el filtro de rutas anterior. Si un cambio así necesita
  publicarse, se fusiona junto a un cambio de `code/powershell`.
- El CHANGELOG generado es más escueto y en inglés. Las entradas hasta 10.9.2 siguen en castellano y
  con su detalle.
- El secreto `RELEASE_PLEASE_TOKEN` vence según cómo se cree. Si vence, la PR de release deja de
  actualizarse y `release-please.yml` falla en cada push a `main` hasta renovarlo.
- Los chequeos requeridos de `main` deberían incluir `pr title · conventional commit`, además de
  `Pester`, que ya incluye la paridad de versiones.
