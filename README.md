<p align="center">
  <img src="app/logo.png" width="96" alt="Logo de USBrain">
  <br>
  <img src="app/wordmark.png" width="420" alt="USBrain · Personal AI Suite">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D4" alt="Windows 10 | 11">
  <img src="https://img.shields.io/badge/modelos-locales%20(GGUF)-22c3ee" alt="Modelos locales GGUF">
  <img src="https://img.shields.io/badge/sin%20instalar-portable-success" alt="Portable">
  <img src="https://img.shields.io/badge/licencia-MIT-blue" alt="Licencia MIT">
</p>

> **EN** · Portable personal AI suite on a USB stick: chat, documents and a terminal coding agent running local models (KoboldCpp) on Windows. No install, works offline.

Tu suite de IA personal en un pendrive. Funciona en **Windows 10/11 sin instalar nada** y usa **modelos locales**: tus conversaciones y documentos no salen del PC.

## Qué incluye

**App de escritorio** (`USBrain.exe`)
- Chat con modelos locales `.gguf`: los del pendrive y los de carpetas del PC.
- Imágenes (con modelos con visión, como Gemma), PDF y archivos adjuntos.
- Dictado por voz sin internet (Whisper).
- Proyectos con archivos de contexto, plantillas, búsqueda en el historial y compactar la conversación cuando se llena la memoria.
- Buscador y descarga de modelos de Hugging Face, con aviso de si caben en tu PC y comprobación de huella.
- Opcional: servicios online compatibles con OpenAI (con tu clave) y Claude Code.
- Copia de seguridad y manual completo (F1).

**Agente de terminal** (`usbrain`, en Rust)
- Como Claude Code, pero con el modelo local: lee, busca, edita archivos y ejecuta comandos en la carpeta donde lo abres.
- Pide permiso antes de cada cambio y guarda una copia de lo que modifica.
- `usbrain -p "tarea"`: un encargo y sale. Sirve para que otro programa (por ejemplo, Claude Code) le delegue tareas sencillas.

## Capturas

<p align="center">
  <img src="docs/app.jpg" width="800" alt="Ventana principal de USBrain">
  <br><em>Ventana principal: modelos del pendrive, del PC y de Claude en el mismo selector</em>
</p>

<p align="center">
  <img src="docs/descargas.jpg" width="800" alt="Buscador de modelos de Hugging Face">
  <br><em>Descarga de modelos: te dice si cada uno cabe en tu gráfica, va en parte a la RAM o es demasiado grande</em>
</p>

<p align="center">
  <img src="docs/cli.png" width="756" alt="Agente de terminal usbrain">
  <br><em>Agente de terminal <code>usbrain</code></em>
</p>

## Empezar

1. Descarga **[KoboldCpp](https://github.com/LostRuins/koboldcpp/releases)** (probado con la 1.125.1, versión `nocuda` para Vulkan) y déjalo en la raíz del pendrive como `koboldcpp.exe`.
2. Mete uno o más modelos `.gguf` en `modelos\`, o descárgalos desde la propia app (botón ⬇️).
3. Doble clic en `USBrain.exe`, elige un modelo y pulsa **Levantar**. La primera vez tarda 2–3 minutos.

Para usar el agente de terminal, actívalo en Ajustes (añade `app\bin` al PATH) y escribe `usbrain` en cualquier carpeta. Dentro: `/help`, `/model`, `/new`, `/auto`, `/think`, `/claude` y `/exit`.

## ¿Qué modelo uso?

Depende de tu gráfica y tu RAM; la ventana de descargas te dice si cada modelo cabe. Como referencia, con una RX 570 de 8 GB y 32 GB de RAM:

| Modelo | Tamaño | Velocidad | Para qué |
|---|---|---|---|
| Qwen3-4B-Instruct-2507 (Q4_0) | 2,2 GB | ~18 tokens/s | Rápido, tareas sencillas |
| Gemma 4 E4B (Q4_0) | 4,3 GB | ~12 tokens/s | Chat general y visión |
| Nemotron 3.5 Bolt E4B (Q4_K_M) | 5,8 GB | ~12 tokens/s | Chat general; puede razonar (`/think`) |
| Qwen3.6-35B-A3B (IQ4_XS) | 16,5 GB | ~7 tokens/s | Programación (el agente de terminal) |

Comparativa de un juego hecho con el mismo prompt por Claude Opus 5.5 y por el modelo local: [INFORME-NOID.md](INFORME-NOID.md).

## Estructura

```
LEEME.txt          instrucciones rápidas para el usuario final
app/
  server.ps1       servidor local (PowerShell 5.1, http://localhost:8080)
  index.html       toda la interfaz (un solo archivo, sin frameworks)
  manual.html      manual de usuario
  launcher.cs      código de USBrain.exe
  vendor/          pdf.js (Mozilla, Apache-2.0)
  cli/             agente de terminal usbrain (Rust)
desplegar.ps1      compila y copia todo a un pendrive
docs/              capturas para este README
```

No están en el repositorio (cada uno pone los suyos): `koboldcpp.exe`, los modelos y los datos del usuario (`config.json`, `chats\`, `proyectos\`…).

## Compilar

Requisitos: [Rust](https://rustup.rs) y Windows (el lanzador usa el `csc.exe` que trae .NET Framework).

```powershell
.\desplegar.ps1 E:
```

Compila y prueba el CLI, compila `USBrain.exe` y copia la app a la unidad indicada. Esa unidad tiene que tener ya `koboldcpp.exe`.

## Privacidad

Todo funciona en local: el servidor solo escucha en `localhost` y los modelos se ejecutan en tu PC. Solo se usa internet si tú lo pides: descargar modelos o usar un servicio online con tu propia clave.

## Licencia

[MIT](LICENSE). Incluye pdf.js de Mozilla (Apache-2.0). KoboldCpp se descarga aparte y tiene su propia licencia (AGPL-3.0).
