# macss-devops 🚀

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1+-blue.svg)](https://github.com/PowerShell/PowerShell)
[![Version](https://img.shields.io/badge/version-3.0.0-green.svg)](./code/powershell/macss-devops.psd1)

Módulo de PowerShell publicado como macss-devops para automatizar operaciones DevOps: desarrollo, testing, CI/CD y despliegue.

## 📦 Instalación

```powershell
Install-Module macss-devops -Repository PSGallery -Scope CurrentUser
Import-Module macss-devops
```

Desarrollo local desde este repo:

```powershell
Import-Module .\code\powershell\macss-devops.psd1 -Force
```

## 🏗️ Arquitectura Modular

Este módulo sigue una **estructura modular por función**, donde cada cmdlet tiene sus propios recursos organizados:

```
PSDevOps/
├── code/
│   └── powershell/
│       ├── Functions/       # Cmdlets públicos (exportados)
│       ├── Private/         # Funciones auxiliares (no exportadas)
│       ├── Resources/       # Recursos específicos por función
│       │   └── [Función]/
│       │       ├── README.md
│       │       ├── templates/
│       │       └── examples/
│       ├── macss-devops.psd1
│       ├── macss-devops.psm1
│       └── test/            # Tests Pester
```

📖 **[Guía completa de estructura modular](ESTRUCTURA-MODULAR.md)**

## 🎯 Cmdlets Disponibles

| Cmdlet | Descripción | Documentación |
|--------|-------------|---------------|
| `Invoke-FlutterBuild` | Compilar una app Flutter y dejar el resultado en `release/`: APK (`-Apk`, por omisión), App Bundle para Google Play con la firma comprobada (`-AppBundle`), web (`-Web`) o Windows (`-Windows`), con el env file del ambiente (`-EnvFile .env.uat`) | `Get-Help Invoke-FlutterBuild` |
| `Invoke-DartBuild` | Compilar un CLI Dart a un ejecutable de un solo archivo, uno por ambiente (`-EnvFile .env.uat` → `release/ma-uat.exe`) | [Docs](code/powershell/Resources/Invoke-DartBuild/README.md) |
| `New-FlutterFlavorAssets` | Ícono (clásico y adaptativo), nombre y lista de ambientes de cada flavor, desde `flavors.json` | `Get-Help New-FlutterFlavorAssets` |
| `Invoke-SqlPackage` | Gestión declarativa de BD SQL Server | `Get-Help Invoke-SqlPackage` |
| `Invoke-PgSchema` | Gestión declarativa de BD PostgreSQL (local y Cloud SQL) | `Get-Help Invoke-PgSchema` |
| `Invoke-OraSchema` | Gestión declarativa de un esquema de Oracle, desde 11.2, con comparación propia (`-Init`, `-Plan`, `-Apply`). Requiere PowerShell 7.4 | [Docs](code/powershell/Resources/Invoke-OraSchema/README.md) |
| `Publish-CloudRun` | Despliegue de un servicio de Cloud Run | `Get-Help Publish-CloudRun` |
| `Publish-FirebaseHosting` | Compilar una web Flutter y publicarla en Firebase Hosting (`-Plan`, `-Apply`) | [Docs](code/powershell/Resources/Publish-FirebaseHosting/README.md) |
| `Publish-AppGoogle` | Publicar un Android App Bundle ya compilado en una pista de Google Play (`-Plan`, `-Apply`) | [Docs](code/powershell/Resources/Publish-AppGoogle/README.md) |
| `Publish-FlutterWeb` | Compilar y desplegar Flutter Web (`-Init`, `-Publish`, `-DeployReport`) | `Get-Help Publish-FlutterWeb` |
| `Publish-StaticWeb` | Compilar un sitio estático de cualquier framework con el build de `publish.yaml` y publicarlo con nginx, verificando el release servido (`-Init`, `-Plan`, `-Apply`); listar los releases del servidor y volver a uno (`-ShowReleases`, `-RollbackTo`); borrar los releases viejos con `releases.keep` (`-PruneReleases`, ADR 0033) | `Get-Help Publish-StaticWeb` |
| `Publish-NodeApi` | Desplegar una API Node.js/TypeScript con pm2 o systemd y healthcheck (`-Init`, `-Plan`, `-Apply`, `-PushShared`); listar los releases del servidor y volver a uno, reiniciando y verificando el proceso (`-ShowReleases`, `-RollbackTo`). Arma el artefacto desde el commit HEAD en un clon superficial temporal en Linux (WSL en Windows), con su `.git` para los builds que usan git, sin tocar la carpeta del proyecto, y exige el mismo major de Node en el build y en el servidor (ADR 0031). El gestor de paquetes sale del campo `packageManager` del `package.json` más cercano: sin él o con `npm@…`, npm; con `pnpm@X.Y.Z` (pnpm 10 o posterior, versión exacta), usa el repositorio entero en HEAD, instala esa versión de pnpm en el temporal y corre `pnpm install --frozen-lockfile` y `pnpm deploy`, con workspaces, `workspace:*` y parches; cualquier otro valor (yarn, bun, pnpm 9, un rango) bloquea el plan y `-Apply` se niega (ADR 0034). Con `health.releaseField`, el healthcheck tiene que decir qué release responde (ADR 0027 §6). Con pm2, no despliega si una app del ecosystem no declara su `cwd` en `current` (ADR 0005 §4). Con `releases.keep`, borra los releases viejos después de un healthcheck OK, nunca uno en uso (`-PruneReleases`, ADR 0033) | `Get-Help Publish-NodeApi` |
| `Publish-DartApi` | Compilar una API Dart a un binario Linux y desplegarla por SSH con pm2 o systemd (`-Init`, `-Plan`, `-Apply`); borrar los releases viejos con `releases.keep` (`-PruneReleases`, ADR 0033) | `Get-Help Publish-DartApi` |
| `Publish-DockerStack` | Desplegar un stack Docker Compose a un servidor remoto vía SSH (`-Init`, `-Plan`, `-Apply`) | [Docs](code/powershell/Resources/Publish-DockerStack/README.md) |
| `New-DeployUser` | Crear en un servidor la cuenta de despliegue sin sudo, su llave y el alias `<vm>-deploy`, a través del alias del administrador (`-Plan`, `-Apply`) | `Get-Help New-DeployUser` |
| `New-Issue` | Crear issues en GitHub desde markdown | [Docs](code/powershell/Resources/New-Issue/README.md) |
| `Get-SQLiteDB` | Operaciones SQLite | `Get-Help Get-SQLiteDB` |
| `Merge-DevToMain` | Merge automatizado dev→main | `Get-Help Merge-DevToMain` |
| `Export-FileTree` | Exportar árbol de directorios | `Get-Help Export-FileTree` |

```powershell
# Listar todos los cmdlets
Get-Command -Module macss-devops

# Ver ayuda detallada
Get-Help [Cmdlet] -Detailed
```

## ➕ Agregar Nuevas Funciones

### 1. Crear el cmdlet
```powershell
# code/powershell/Functions/New-MiFuncion.ps1
function New-MiFuncion {
    [CmdletBinding()]
    param(...)
    
    # Acceso a recursos del módulo
    $templatePath = Join-Path $PSScriptRoot "..\Resources\New-MiFuncion\templates\template.md"
}
```

### 2. Crear estructura de recursos
```bash
mkdir code/powershell/Resources/New-MiFuncion/{templates,examples}
```

### 3. Agregar documentación y recursos
```
code/powershell/Resources/New-MiFuncion/
├── README.md              # Documentación completa
├── templates/             # Plantillas reutilizables
│   └── template.md
└── examples/              # Ejemplos funcionales
    └── example.md
```

### 4. Actualizar manifiesto
```powershell
# code/powershell/macss-devops.psd1
FunctionsToExport = @(
    'New-Issue'
    , 'New-MiFuncion'  # ← Agregar aquí
)
```

### 5. Crear test
```powershell
# code/powershell/test/Test-MiFuncion.ps1
$moduleRoot = Split-Path -Parent $PSScriptRoot
$examplePath = Join-Path $moduleRoot "Resources\New-MiFuncion\examples\example.md"

New-MiFuncion -Path $examplePath -WhatIf
```

📖 **[Ver guía detallada](ESTRUCTURA-MODULAR.md#-cómo-agregar-una-nueva-función)**

## 🔐 Servidores y usuarios de despliegue

- **Alias SSH:** `<vm>-<usuario>`. El administrador conserva su alias de siempre (p. ej. `web`), con sudo; los despliegues usan `web-deploy`.
- **Usuario de despliegue:** se llama `deploy`. Sin clave (solo llave SSH), sin sudo y fuera de los grupos `sudo`, `wheel`, `admin` y `docker`. Otro nombre solo si `deploy` está ocupado o una política lo exige (`-User`).
- **Llave:** una por servidor, en `~/.ssh/<vm>-deploy`.
- **Preparación única** (crear la cuenta, las carpetas de cada app, el site de nginx): la hace un administrador con su alias. Los despliegues nunca usan sudo; si falta algo, el `-Plan` lo bloquea y da el comando.

```powershell
New-DeployUser -Server web -Plan    # solo lee
New-DeployUser -Server web -Apply   # crea deploy, ~/.ssh/web-deploy y el alias web-deploy
```

## 🛠️ Requisitos

- **PowerShell 5.1+**
- Requisitos específicos por función (ver documentación de cada cmdlet)

## 📝 Convenciones

- **Nomenclatura:** Usar [verbos aprobados](valid-verb.md) en formato `Verb-Noun`
- **Funciones públicas:** `code/powershell/Functions/` (un archivo por cmdlet)
- **Funciones privadas:** `code/powershell/Private/` (helpers compartidos)
- **Recursos:** `code/powershell/Resources/[Función]/` (templates, ejemplos, docs)
- **Tests:** `code/powershell/test/*.Tests.ps1`
- **Versión y CHANGELOG:** no se editan en las PR. El título de la PR es un Conventional Commit (`fix:`, `feat:`, `feat!:`), y Release Please sube `ModuleVersion`, escribe el CHANGELOG y publica en PSGallery al fusionar su PR de release ([ADR 0030](docs/adr/0030-versiones-y-changelog-con-release-please.md))

## 👤 Autor

**@ccisnedev** | [ccisne.dev](https://ccisne.dev)

## 📄 Licencia

Copyright © 2024 CCISNEDEV. All rights reserved.

---

**¡Happy DevOps! 🚀**
