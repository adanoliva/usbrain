# Copia el codigo al pendrive, compila el CLI y el lanzador. Uso: .\desplegar.ps1 F:
# No borra nada en el pendrive: solo copia y sobrescribe archivos de app\.
param([Parameter(Mandatory)][string]$Destino)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot; $dst = $Destino.TrimEnd('\') + '\'
if (-not (Test-Path "$dst\koboldcpp.exe")) { throw "$dst no parece un pendrive de USBrain (no hay koboldcpp.exe)" }
if (Get-Process usbrain -ErrorAction SilentlyContinue) { throw 'Cierra usbrain antes de desplegar' }

robocopy "$src\app" "$dst\app" /E /XD bin target /NP /NFL /NDL /NJH /NJS | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy ha fallado ($LASTEXITCODE)" }
Copy-Item "$src\LEEME.txt" $dst -Force

$env:CARGO_TARGET_DIR = "$env:LOCALAPPDATA\usbrain-cli-target"
Push-Location "$src\app\cli"; try { cargo test --release -q; if ($LASTEXITCODE) { throw 'fallan las pruebas del CLI' }; cargo build --release -q } finally { Pop-Location }
New-Item -ItemType Directory -Force "$dst\app\bin" | Out-Null
Copy-Item "$env:CARGO_TARGET_DIR\release\usbrain.exe" "$dst\app\bin\usbrain.exe" -Force

# El lanzador solo se puede recompilar con USBrain cerrado
if (Get-Process USBrain -ErrorAction SilentlyContinue) { Write-Warning 'USBrain esta abierto: no recompilo USBrain.exe' }
else { & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /codepage:65001 /target:winexe "/win32icon:$src\app\icono.ico" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "/out:$dst\USBrain.exe" "$src\app\launcher.cs" }
"Desplegado en $dst"
