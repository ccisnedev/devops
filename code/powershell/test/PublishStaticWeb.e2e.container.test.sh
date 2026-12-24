#!/usr/bin/env bash
# End-to-end del lado servidor de Publish-StaticWeb (ADR 0023) en un contenedor Linux limpio con
# nginx REAL. Ejercita juntos:
#   1. Install-StaticWeb.sh   — tar.gz -> releases/<v+sha>, verificación previa, current atómico.
#   2. Configure-NginxSite.sh — site nuevo en modo 'files' (export de Next.js) y en modo 'spa'.
#   3. El sondeo de WebVerification.ps1 (generado en el host con pwsh), que lee macss-release.json.
#
# Casos:
#   - Release 1 y 2 de la MISMA versión con commits distintos: current se mueve y el sondeo
#     distingue cuál se sirve.
#   - Un artefacto sin manifiesto o con el manifiesto de otro release se rechaza sin tocar current
#     ni dejar el directorio temporal.
#   - Rutas 'files': /casos -> casos.html, lo inexistente -> 404 con 404.html.
#   - Rutas 'spa' (y sin __ROUTING__, como lo llama Publish-FlutterWeb): deep link -> index.html.
#   - Un 'current' que es un directorio y no un symlink no se pisa.
#   - La instalación corre como un usuario SIN sudo dueño de la carpeta (ADR 0023 §7); una
#     carpeta ajena o inexistente se rechaza con el comando de la preparación única.
#
# Usage: bash PublishStaticWeb.e2e.container.test.sh
# Requires: docker, pwsh.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS_DIR="$(cd "$HERE/../Private/scripts" && pwd)"
IMG="debian:bookworm-slim"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# En Git Bash (Windows), pwsh y docker necesitan rutas C:/...; en Linux cygpath no existe.
native() { cygpath -m "$1" 2>/dev/null || echo "$1"; }

# El sondeo real, generado por el módulo (no una copia): si WebVerification.ps1 cambia, se prueba.
pwsh -NoProfile -Command ". '$(native "$HERE")/../Private/WebVerification.ps1'; New-WebVerificationScript -Port 8080 -VersionPath 'macss-release.json'" \
    | tr -d '\r' > "$WORK/verify.sh"
grep -q "macss-release.json" "$WORK/verify.sh" || { echo "FAIL: el sondeo generado no lee macss-release.json"; exit 1; }

MSYS_NO_PATHCONV=1 docker run --rm -v "$(native "$SCRIPTS_DIR"):/scripts:ro" -v "$(native "$WORK"):/work:ro" "$IMG" bash -euo pipefail -c '
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx-light iproute2 curl procps sudo >/dev/null
  rm -f /etc/nginx/sites-enabled/default
  # Usuario de despliegue sin sudo; la preparación única le da su carpeta.
  useradd -m -s /bin/bash deploy
  install -d -o deploy -g deploy -m 755 /var/www/web

  cat > /usr/local/bin/systemctl <<"SH"
#!/bin/bash
case "$1" in
  reload)  nginx -t && { nginx -s reload 2>/dev/null || nginx; } ;;
  *)       : ;;
esac
SH
  chmod +x /usr/local/bin/systemctl

  NAME=web
  PORT=8080
  fail() { echo "  FAIL: $*"; exit 1; }

  # Artefacto falso con la forma de un export de Next.js. $1 = release, $2 = manifiesto (opcional)
  make_archive() {
    local rel="$1" manifest="${2-}"
    rm -rf /tmp/site && mkdir -p /tmp/site/_next/static
    echo "<html>inicio $rel</html>" > /tmp/site/index.html
    echo "<html>casos $rel</html>"  > /tmp/site/casos.html
    echo "<html>no existe</html>"   > /tmp/site/404.html
    echo "console.log(1)"           > /tmp/site/_next/static/app.js
    if [ "$manifest" != "none" ]; then
      echo "{\"name\":\"web\",\"version\":\"1.0.0\",\"release\":\"${manifest:-$rel}\"}" > /tmp/site/macss-release.json
    fi
    tar -czf "/tmp/${NAME}_web_${rel}.tar.gz" -C /tmp/site .
    chown deploy:deploy "/tmp/${NAME}_web_${rel}.tar.gz"   # lo sube el usuario de despliegue
  }

  install_release() {
    local rel="$1"
    sed -e "s/__NAME__/${NAME}/g" -e "s/__RELEASE__/${rel}/g" -e "s#__WEB_ROOT__#/var/www#g" \
        -e "s#__ARCHIVE__#/tmp/${NAME}_web_${rel}.tar.gz#g" -e "s/__MANIFEST__/macss-release.json/g" \
        -e "s/__ACTOR__/e2e@test/g" /scripts/Install-StaticWeb.sh > /tmp/install.body
    # Como Get-ReleaseScript: Release-Lib.sh va antepuesto (ADR 0026).
    cat /scripts/Release-Lib.sh /tmp/install.body > /tmp/install.sh
    chmod 644 /tmp/install.sh
    su deploy -s /bin/bash -c "bash /tmp/install.sh"
  }

  served_release() { bash /work/verify.sh | sed -n "s/^RELEASE://p"; }

  R1="v1.0.0+aaaaaaa"
  R2="v1.0.0+bbbbbbb"

  # ── 1. Primer release ──
  make_archive "$R1"
  install_release "$R1" | tee /tmp/i1.out
  [ "$(grep -c "^DEPLOYED:$R1$" /tmp/i1.out)" -eq 1 ] || fail "DEPLOYED no aparece una vez"
  REL1="/var/www/$NAME/releases/$R1"
  [ "$(readlink /var/www/$NAME/current)" = "$REL1" ] || fail "current no apunta a $R1"
  [ "$(stat -c %U "$REL1/index.html")" = "deploy" ]    || fail "los archivos no son del usuario de despliegue"
  [ "$(stat -c %a "$REL1/index.html")" = "644" ]       || fail "los archivos no son 644"
  [ "$(stat -c %a "$REL1/_next")" = "755" ]            || fail "los directorios no son 755"
  [ ! -e "/tmp/${NAME}_web_${R1}.tar.gz" ]             || fail "el tar.gz subido no se borró"
  [ -z "$(ls -A /var/www/$NAME/releases | grep staging || true)" ] || fail "quedó el directorio temporal"
  echo "  install sin sudo: release, current, dueño y permisos OK"

  # ── 2. Site nuevo en modo files ──
  sed -e "s/__NAME__/${NAME}/g" -e "s/__PORT__/${PORT}/g" -e "s/__ROUTING__/files/g" -e "s/__CMDLET__/Publish-StaticWeb/g" \
      /scripts/Configure-NginxSite.sh > /tmp/nginx.sh
  bash /tmp/nginx.sh | tee /tmp/n1.out
  grep -q "^NGINX:CREATED$" /tmp/n1.out || fail "esperaba NGINX:CREATED"
  SITE=/etc/nginx/sites-available/$NAME
  grep -q "root /var/www/$NAME/current;"               "$SITE" || fail "root no apunta a current"
  grep -q "try_files \$uri \$uri.html \$uri/ =404;"    "$SITE" || fail "falta try_files del modo files"
  grep -q "error_page 404 /404.html;"                  "$SITE" || fail "falta error_page 404"
  grep -q "Publish-StaticWeb"                          "$SITE" || fail "el comentario no nombra el cmdlet"
  sleep 1
  [ "$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:$PORT/)" = "200" ]        || fail "/ no responde 200"
  curl -s http://127.0.0.1:$PORT/casos | grep -q "casos $R1"                            || fail "/casos no sirve casos.html"
  [ "$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:$PORT/no/existe)" = "404" ] || fail "lo inexistente no es 404"
  curl -s http://127.0.0.1:$PORT/no/existe | grep -q "no existe"                         || fail "el 404 no usa 404.html"
  [ "$(served_release)" = "$R1" ] || fail "el sondeo no lee $R1"
  echo "  nginx files: /, /casos, 404 y sondeo ($R1) OK"

  # ── 3. Misma versión, otro commit: current se mueve y el sondeo lo distingue ──
  make_archive "$R2"
  install_release "$R2" > /tmp/i2.out
  grep -q "Release anterior: $R1" /tmp/i2.out || fail "no informa el release anterior"
  [ "$(readlink /var/www/$NAME/current)" = "/var/www/$NAME/releases/$R2" ] || fail "current no pasó a $R2"
  [ -d "$REL1" ] || fail "el release anterior no se conserva"
  [ "$(served_release)" = "$R2" ] || fail "el sondeo no lee $R2"
  curl -s http://127.0.0.1:$PORT/casos | grep -q "casos $R2" || fail "nginx sigue sirviendo $R1"
  echo "  segundo release: current atómico a $R2, $R1 conservado OK"

  # ── 4. Artefactos rechazados: current no se toca ──
  R3="v1.0.0+ccccccc"
  make_archive "$R3" none
  if install_release "$R3" > /tmp/i3.out 2>&1; then fail "aceptó un artefacto sin manifiesto"; fi
  grep -q "falta macss-release.json" /tmp/i3.out || fail "el error no nombra el manifiesto"
  make_archive "$R3" "$R1"
  if install_release "$R3" > /tmp/i4.out 2>&1; then fail "aceptó el manifiesto de otro release"; fi
  grep -q "no declara el release $R3" /tmp/i4.out || fail "el error no nombra el release"
  [ "$(readlink /var/www/$NAME/current)" = "/var/www/$NAME/releases/$R2" ] || fail "un artefacto rechazado movió current"
  [ ! -e "/var/www/$NAME/releases/$R3" ] || fail "un artefacto rechazado dejó su release"
  [ -z "$(ls -A /var/www/$NAME/releases | grep staging || true)" ] || fail "quedó el directorio temporal tras el rechazo"
  echo "  rechazos: sin manifiesto y manifiesto ajeno, current intacto OK"

  # ── 5. Reinstalar el mismo release lo reemplaza ──
  make_archive "$R2"
  install_release "$R2" > /tmp/i5.out
  grep -q "ya existe: se reemplaza" /tmp/i5.out || fail "no avisa del reemplazo"
  [ "$(served_release)" = "$R2" ] || fail "tras reinstalar no sirve $R2"
  echo "  reinstalar el mismo release OK"

  # ── 6. Idempotencia del site ──
  bash /tmp/nginx.sh | grep -q "^NGINX:EXISTS$" || fail "un segundo Configure no reportó NGINX:EXISTS"
  echo "  nginx: segundo run -> NGINX:EXISTS OK"

  # ── 7. Modo spa, y sin __ROUTING__ (como lo llama Publish-FlutterWeb) ──
  for variant in spa legacy; do
    n="spa-$variant"; p=$([ $variant = spa ] && echo 8081 || echo 8082)
    mkdir -p /var/www/$n/releases/v1 && echo "<html>$n</html>" > /var/www/$n/releases/v1/index.html
    ln -sfn /var/www/$n/releases/v1 /var/www/$n/current
    if [ $variant = spa ]; then
      sed -e "s/__NAME__/$n/g" -e "s/__PORT__/$p/g" -e "s/__ROUTING__/spa/g" /scripts/Configure-NginxSite.sh > /tmp/n.sh
    else
      sed -e "s/__NAME__/$n/g" -e "s/__PORT__/$p/g" /scripts/Configure-NginxSite.sh > /tmp/n.sh
    fi
    bash /tmp/n.sh > /dev/null
    grep -q "try_files \$uri \$uri/ /index.html;" /etc/nginx/sites-available/$n || fail "$n: falta el fallback spa"
    grep -q "Publish-FlutterWeb\|Publish-StaticWeb" /etc/nginx/sites-available/$n || fail "$n: comentario sin cmdlet"
    sleep 1
    curl -s http://127.0.0.1:$p/una/ruta/profunda | grep -q "$n" || fail "$n: el deep link no sirve index.html"
  done
  grep -q "Publish-FlutterWeb" /etc/nginx/sites-available/spa-legacy || fail "sin __CMDLET__ debe nombrar Publish-FlutterWeb"
  echo "  nginx spa y sin placeholders nuevos (Publish-FlutterWeb): deep link OK"

  # ── 8. current que no es symlink no se pisa ──
  install -d -o deploy -g deploy /var/www/plano && mkdir -p /var/www/plano/current
  NAME=plano; make_archive "$R1"
  if install_release "$R1" > /tmp/i6.out 2>&1; then fail "pisó un current que no es symlink"; fi
  grep -q "no es un symlink" /tmp/i6.out || fail "el error no explica el current"
  [ -d /var/www/plano/current ] && [ ! -L /var/www/plano/current ] || fail "el current plano cambió"
  [ ! -e "/var/www/plano/releases/$R1" ] || fail "dejó una release que nadie sirve"
  echo "  current plano: rechazado sin tocarlo OK"

  # ── 9. Carpeta ajena y carpeta inexistente: se rechazan con la preparación única ──
  mkdir -p /var/www/ajeno
  NAME=ajeno; make_archive "$R1"
  if install_release "$R1" > /tmp/i7.out 2>&1; then fail "instaló en una carpeta de root"; fi
  grep -q "no es escribible por deploy" /tmp/i7.out || fail "el error no explica el dueño"
  grep -q "sudo chown -R \"deploy:deploy\" /var/www/ajeno" /tmp/i7.out || fail "el error no da el chown"
  [ -z "$(ls -A /var/www/ajeno)" ] || fail "escribió algo en la carpeta ajena"
  NAME=nuevo; make_archive "$R1"
  if install_release "$R1" > /tmp/i8.out 2>&1; then fail "instaló sin poder crear la carpeta"; fi
  grep -q "sudo install -d -o \"deploy\" -g \"deploy\" -m 755 /var/www/nuevo" /tmp/i8.out || fail "el error no da el install -d"
  [ ! -e /var/www/nuevo ] || fail "creó la carpeta sin permiso"
  echo "  carpeta ajena e inexistente: rechazadas con la preparación única OK"
'
echo "ALL STATICWEB E2E CONTAINER TESTS PASSED"
