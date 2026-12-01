#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Destino,
    [string]$DestinoExterno
)

$ErrorActionPreference = 'Stop'

function Elegir-Carpeta([string]$Mensaje, [string]$Inicial) {
    $selector = New-Object System.Windows.Forms.FolderBrowserDialog
    try {
        $selector.Description = $Mensaje
        $selector.SelectedPath = $Inicial
        if ($selector.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            return $selector.SelectedPath
        }
    } finally {
        $selector.Dispose()
    }
}

function Obtener-Carpeta([string]$Ruta) {
    $elemento = Get-Item -LiteralPath $Ruta
    if ($elemento -isnot [System.IO.DirectoryInfo]) {
        throw "Elige una carpeta existente: $Ruta"
    }
    return $elemento.FullName
}

function Ejecutar([string]$Programa, [string[]]$Argumentos) {
    & $Programa @Argumentos
    if ($LASTEXITCODE -ne 0) {
        throw "$Programa terminó con el código $LASTEXITCODE. Revisa el mensaje que aparece arriba."
    }
}

function Guardar-Lfs([string]$Espejo) {
    $almacen = Join-Path $Espejo 'lfs'
    $config = @('-C', $Espejo)
    $json = Ejecutar git ($config + @('lfs', 'ls-files', '--all', '--json'))
    $inventario = ($json -join "`n") | ConvertFrom-Json
    $objetos = @{}
    foreach ($archivo in $inventario.files) {
        if ($archivo.oid -cnotmatch '^[0-9a-f]{64}$' -or $archivo.oid_type -ne 'sha256') {
            throw 'Git LFS devolvió un identificador de objeto inválido.'
        }
        $objetos[$archivo.oid] = $archivo.size
    }
    if ($objetos.Count -gt 0) {
        # Mantiene los objetos dentro del espejo aunque se mueva a otro disco.
        Ejecutar git ($config + @('config', '--local', 'lfs.storage', 'lfs')) | Out-Host
        Write-Host "  Descargando $($objetos.Count) objetos de Git LFS..."
        Ejecutar git ($credencialesGit + $config + @('lfs', 'fetch', '--all', 'origin')) | Out-Host
        foreach ($oid in $objetos.Keys) {
            $relativa = 'objects/{0}/{1}/{2}' -f $oid.Substring(0, 2), $oid.Substring(2, 2), $oid
            $fichero = Get-Item -LiteralPath (Join-Path $almacen $relativa)
            if ($fichero.Length -ne $objetos[$oid] -or (Get-FileHash -LiteralPath $fichero.FullName).Hash -ine $oid) {
                throw "Objeto LFS incompleto o dañado: $oid"
            }
        }
    }
    return $objetos.Count
}

function Probar-Restauracion([string]$Espejo, [string]$Commit) {
    $prueba = Join-Path ([System.IO.Path]::GetTempPath()) ('restauracion-github-' + [guid]::NewGuid().ToString('N'))
    try {
        # Los objetos LFS se verifican por separado en el espejo.
        Ejecutar git @('-c', 'filter.lfs.process=', '-c', 'filter.lfs.smudge=', '-c', 'filter.lfs.required=false',
            'clone', '--no-local', '--', $Espejo, $prueba) | Out-Host
        $restaurado = Ejecutar git @('-C', $prueba, 'rev-parse', '--verify', 'HEAD')
        if ($restaurado -ne $Commit) {
            throw 'El commit restaurado difiere del que se guardó en el espejo.'
        }
    } finally {
        if (Test-Path -LiteralPath $prueba) {
            Remove-Item -LiteralPath $prueba -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Copiar-Y-Verificar([string]$Origen, [string]$Ubicacion, [string]$Nombre) {
    $temporal = Join-Path $Ubicacion ($Nombre + '_incompleta')
    $final = Join-Path $Ubicacion $Nombre
    if ((Test-Path -LiteralPath $temporal) -or (Test-Path -LiteralPath $final)) {
        throw "Ya existe una carpeta con este nombre en $Ubicacion."
    }
    Write-Host "Copiando a $temporal"
    New-Item -ItemType Directory -Path $temporal | Out-Null
    Get-ChildItem -LiteralPath $Origen -Force | Copy-Item -Destination $temporal -Recurse -Force

    Write-Host 'Comparando todos los archivos de ambas copias (SHA-256)...'
    $archivos = @(Get-ChildItem -LiteralPath $Origen -File -Recurse -Force)
    $copiados = @(Get-ChildItem -LiteralPath $temporal -File -Recurse -Force)
    if ($archivos.Count -ne $copiados.Count) {
        throw 'Las dos carpetas contienen una cantidad distinta de archivos.'
    }
    foreach ($archivo in $archivos) {
        $relativa = $archivo.FullName.Substring($Origen.Length + 1)
        $copia = Join-Path $temporal $relativa
        if ((Get-FileHash -LiteralPath $archivo.FullName).Hash -ne (Get-FileHash -LiteralPath $copia).Hash) {
            throw "El archivo copiado no coincide: $relativa"
        }
    }
    [System.IO.Directory]::Move($temporal, $final)
    return $final
}

try {
    Write-Host 'COPIA DE SEGURIDAD DE GITHUB' -ForegroundColor Cyan
    foreach ($herramienta in 'git', 'gh') {
        if (-not (Get-Command $herramienta -CommandType Application -ErrorAction SilentlyContinue)) {
            throw "No encuentro $herramienta. Consulta LEEME.txt, instala la herramienta y vuelve a abrir el programa."
        }
    }
    $versionLfs = & git lfs version
    if ($LASTEXITCODE -ne 0 -or $versionLfs -notmatch 'git-lfs/(\d+\.\d+\.\d+)') {
        throw 'No encuentro Git LFS. Instala o actualiza Git para Windows con Git LFS.'
    }
    if ([version]$Matches[1] -lt [version]'3.7.0') {
        throw 'Actualiza Git LFS a la versión 3.7.0 o posterior.'
    }

    if (-not $Destino) {
        Add-Type -AssemblyName System.Windows.Forms
        $perfil = [System.Environment]::GetFolderPath('UserProfile')
        $Destino = Elegir-Carpeta 'Elige dónde guardar la copia de GitHub' $perfil
        if (-not $Destino) {
            Write-Host 'Copia cancelada.'
            exit 0
        }
        $respuesta = [System.Windows.Forms.MessageBox]::Show(
            '¿Quieres guardar también una segunda copia en otro disco o USB?',
            'Segunda copia de GitHub', [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($respuesta -eq [System.Windows.Forms.DialogResult]::Yes) {
            $DestinoExterno = Elegir-Carpeta 'Elige la carpeta para la segunda copia' $Destino
        }
    }
    $Destino = Obtener-Carpeta $Destino
    if ($DestinoExterno) {
        $DestinoExterno = Obtener-Carpeta $DestinoExterno
        if ($Destino -eq $DestinoExterno) {
            throw 'Elige dos carpetas distintas para guardar dos copias.'
        }
    }

    $cuenta = & gh api --hostname github.com user --jq '.login'
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Inicia sesión en GitHub en el navegador para continuar.'
        Ejecutar gh @('auth', 'login', '--hostname', 'github.com', '--git-protocol', 'https', '--web') | Out-Host
        $cuenta = Ejecutar gh @('api', '--hostname', 'github.com', 'user', '--jq', '.login')
    }
    if ($cuenta -notmatch '^[a-zA-Z0-9-]+$') {
        throw 'GitHub no devolvió un nombre de usuario válido.'
    }
    $repos = @(Ejecutar gh @('api', '--hostname', 'github.com', '--paginate',
        'user/repos?affiliation=owner&per_page=100', '--jq', '.[].full_name') | Sort-Object -Unique)
    $patronRepo = '^' + [regex]::Escape($cuenta) + '/[A-Za-z0-9._-]+$'
    if ($repos -notmatch $patronRepo) {
        throw 'GitHub devolvió un nombre de repositorio que no se pudo validar.'
    }
    Write-Host "Cuenta de GitHub: $cuenta | Repositorios encontrados: $($repos.Count)"

    $identificador = [guid]::NewGuid().ToString('N').Substring(0, 6)
    $nombre = 'Copia_Seguridad_GitHub_{0}_{1}' -f (Get-Date -Format 'dd_MM_yyyy_HHmmss'), $identificador
    $enCurso = Join-Path $Destino ($nombre + '_incompleta')
    $terminada = Join-Path $Destino $nombre
    $carpetaRepos = Join-Path $enCurso 'Repositorios'
    New-Item -ItemType Directory -Path $enCurso | Out-Null
    New-Item -ItemType Directory -Path $carpetaRepos | Out-Null
    Set-Content -LiteralPath (Join-Path $enCurso 'repositorios-github.txt') -Value $repos -Encoding UTF8
    $informe = Join-Path $enCurso 'informe.txt'
    Set-Content -LiteralPath $informe -Value @("Cuenta: $cuenta", "Fecha: $(Get-Date -Format o)") -Encoding UTF8

    $credencialesGit = @('-c', 'credential.helper=', '-c', 'credential.helper=!gh auth git-credential')
    $correctos = 0
    $procesados = 0
    $muestra = $null
    foreach ($repo in $repos) {
        $procesados++
        Write-Host "Copiando $repo ($procesados/$($repos.Count))..."
        $nombreRepo = ($repo -split '/', 2)[1]
        $espejo = Join-Path $carpetaRepos "repo-$nombreRepo.git"
        try {
            Ejecutar git ($credencialesGit + @('clone', '--mirror', '--', "https://github.com/$repo.git", $espejo)) | Out-Host
            Ejecutar git @('-C', $espejo, 'fsck', '--full', '--no-dangling') | Out-Host
            $objetosLfs = Guardar-Lfs $espejo
            $commit = & git -C $espejo rev-parse --verify --quiet HEAD
            if ($LASTEXITCODE -eq 0 -and (-not $muestra -or $nombreRepo -ieq 'Capture')) {
                $muestra = @{ Repo = $repo; Espejo = $espejo; Commit = $commit }
            }
            Add-Content -LiteralPath $informe -Value "OK $repo | Git LFS: $objetosLfs objetos"
            $correctos++
        } catch {
            $errorRepo = "ERROR $repo | $($_.Exception.Message)"
            Write-Host $errorRepo -ForegroundColor Red
            Add-Content -LiteralPath $informe -Value $errorRepo
        }
    }

    $fallos = $repos.Count - $correctos
    $resumen = "Repositorios verificados: $correctos/$($repos.Count) | Fallidos: $fallos"
    Write-Host $resumen
    Add-Content -LiteralPath $informe -Value $resumen
    if ($fallos -gt 0) {
        throw "Copia incompleta. Consulta $informe"
    }

    if ($muestra) {
        Write-Host "Probando la restauración de $($muestra.Repo)..."
        try {
            Probar-Restauracion $muestra.Espejo $muestra.Commit
            Add-Content -LiteralPath $informe -Value "Restauración correcta: $($muestra.Repo) | $($muestra.Commit)"
            Write-Host 'Restauración correcta.'
        } catch {
            Add-Content -LiteralPath $informe -Value "ERROR de restauración: $($_.Exception.Message)"
            throw "Falló la prueba de restauración. Consulta $informe"
        }
    } else {
        Add-Content -LiteralPath $informe -Value 'Prueba de restauración omitida. No hay un commit en la rama predeterminada de los repositorios copiados.'
    }

    [System.IO.Directory]::Move($enCurso, $terminada)
    Write-Host "Copia verificada: $terminada" -ForegroundColor Green
    if ($DestinoExterno) {
        $segundaCopia = Copiar-Y-Verificar $terminada $DestinoExterno $nombre
        Write-Host "Segunda copia verificada: $segundaCopia" -ForegroundColor Green
    }
    exit 0
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
