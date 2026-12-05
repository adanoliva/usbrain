# USBrain — notas para trabajar en el proyecto

**Responde SIEMPRE en castellano**: mensajes, resúmenes, preguntas y botones. El usuario lo ha pedido muchas veces.

USBrain es una suite de IA personal y portátil: va en un pendrive, funciona en Windows 10/11 sin instalar nada y usa modelos locales con KoboldCpp.
Esta carpeta es el **código fuente**. Lo que se usa de verdad es el pendrive; se actualiza con `desplegar.ps1`.
Pendientes e ideas: [app/PENDIENTES.md](app/PENDIENTES.md).

## Estructura (igual que la raíz del pendrive)

```
LEEME.txt            instrucciones para el usuario final
app/
  server.ps1         servidor (PowerShell 5.1 + HttpListener, http://localhost:8080)
  index.html         toda la interfaz (un solo archivo, sin frameworks)
  manual.html        manual de usuario (F1 en la app)
  launcher.cs        USBrain.exe: arranca el servidor oculto y abre la ventana (se compila con el csc.exe de Windows)
  PENDIENTES.md      ideas y tareas
  vendor/            pdf.js (Mozilla), para leer PDF sin internet
  cli/               usbrain, el agente de terminal en Rust (tipo Claude Code)
```

Solo en el pendrive, NO en el código: `koboldcpp.exe` (1.125.1, versión Vulkan sin CUDA, 89 MB), `USBrain.exe` y `app/bin/usbrain.exe` (compilados), `modelos/` (.gguf), los datos del usuario (`chats/`, `perfiles/`, `proyectos/`, `plantillas/`, `copias/`) y `config.json`. En `config.json` están los ajustes, `modelDirs` (carpetas de modelos del PC) y `providers`, que guarda **claves de API**: no subirlo nunca.

## Servidor (app/server.ps1)

- Las rutas se calculan desde `$Root = Split-Path $PSScriptRoot -Parent`, así que el servidor funciona en cualquier letra de unidad.
- **Fuera de los comentarios, solo ASCII**: PowerShell 5.1 lee el .ps1 como ANSI. Los textos con tildes van en `index.html`.
- En `[pscustomobject]` usar arrays `@()` y no `List`. Dentro del bucle de peticiones, `continue`.
- Comprobar la sintaxis tras cada cambio:
  `[void][System.Management.Automation.Language.Parser]::ParseFile('app\server.ps1', [ref]$null, [ref]$e); $e`
- Endpoints: `/api/status` (models[{id,name,source usb/pc/online/cli,gb,path}], state off/loading/ready/error, pct), `/api/load`, `/api/unload`, `/api/settings`, `/api/config`, `/api/clipath` (añade `app\bin` al PATH), `/api/backup`, `/api/restore`, `/api/hf/*` (buscar y descargar modelos de Hugging Face), `/api/kobold/latest` y `/api/kobold/update`, `/api/online/*` (servicios en la nube), `/api/chats`…
- El id de un modelo es el nombre del archivo si está en el pendrive, o la ruta completa si está en una carpeta del PC (`modelDirs`).

## Motor: KoboldCpp (puerto 5001)

- Arranque: `--model X --usevulkan --gpulayers -1 --contextsize N --nommap --quiet`, más `--mmproj` (visión) y `--transcribemodel` (voz) si existen.
- Con `--gpulayers -1` se activa el **autofit**: reparte el modelo entre la gráfica y la RAM. En los modelos MoE manda los expertos a la RAM.
- `koboldcpp.exe` es de PyInstaller y crea un proceso hijo: para cerrarlo, matar el árbol con `taskkill /F /T /PID`.
- Endpoints que usamos: `/api/v1/model`, `/api/extra/perf` (last_input_count, last_token_count, last_eval_speed, last_process_speed), `/api/extra/true_max_context_length`, `/api/extra/abort`, `/api/extra/transcribe` y `/v1/chat/completions` (herramientas al estilo OpenAI, con streaming).
- Las llamadas a herramientas anteriores se le enseñan al modelo como texto: `(Made a function call ID to NOMBRE with arguments={...})`. Algunos modelos (Qwen3-Coder) copian ese texto en vez de llamar; el CLI lo convierte en una llamada real (`echo_calls`).
- Con herramientas, KoboldCpp hace una pasada previa de ~90 tokens para decidir si llama a una (~15 s con modelos lentos). Se podría evitar con `--jinja`, pero no está probado.
- **Modelos que razonan**: a Qwen, Nemotron, DeepSeek y R1 se les añade `<think>\n\n</think>\n\n` para que no piensen, salvo que el usuario lo pida. Los que llevan **"Instruct"** en el nombre no razonan nunca y se excluyen (`is_thinker` en el CLI, `THINKERS` en index.html). Si se les mete esa etiqueta, se rompen.

## CLI usbrain (app/cli, Rust)

- Dependencias: `ureq` 2 (sin TLS) y `serde_json`. Para la consola, FFI con kernel32 y msvcrt. Binario de ~700 KB.
- Compilar fuera del pendrive, porque `target/` pesa mucho:
  `$env:CARGO_TARGET_DIR="$env:LOCALAPPDATA\usbrain-cli-target"; cargo test --release; cargo build --release`
- Si la app está abierta, carga el modelo a través de ella (`/api/load`); si no, arranca KoboldCpp por su cuenta con los mismos argumentos. Si ya hay un motor en marcha, lo usa. Y al revés: la app adopta el motor que haya levantado el CLI (`Find-Kobold`, solo el koboldcpp.exe del mismo pendrive).
- Herramientas: listar_archivos (listado compacto), leer_archivo, buscar_texto, editar_archivo (con coincidencia tolerante a la sangría), escribir_archivo y ejecutar_comando. Pide aprobación antes de cada cambio o comando, salvo con `/auto`, y guarda una copia en `copias\cli\`.
- `usbrain --context` muestra lo que recibe el modelo al empezar. Con `USBRAIN_DEBUG=archivo.json` guarda la conversación.
- Comandos en inglés (`/help`, `/model`, `/new`, `/auto`, `/think`, `/exit`; `--model`, `--context`); los de castellano siguen como alias.
- Las pruebas están en `mod comprobaciones`. Hay que añadir una por cada arreglo.

## Hardware de referencia (el PC del usuario)

RX 570 de 8 GB (Vulkan, sin fp16), Ryzen y 28 GB de RAM.
- Gemma/Nemotron E4B: ~12,5 t/s escribiendo. Es el límite de la gráfica, no depende de la configuración.
- Qwen3-4B-Instruct-2507 Q4_0: 17,9 t/s.
- Qwen3-Coder-30B-A3B UD-Q4_K_XL (en `C:\Modelos`): ~7 t/s escribiendo y 26–45 t/s leyendo; ocupa ~12 GB de RAM. Es lento, sobre todo al leer documentos largos.
- Pendrive nuevo de 128 GB: 68 MB/s escribiendo y 122 MB/s leyendo. Su capacidad real está sin comprobar del todo (59 GB escritos bien, pero no releídos).

## Normas de trabajo

- Antes de arrancar un motor de prueba, comprobar que USBrain y usbrain están cerrados. Al terminar, cerrar solo los procesos propios, por PID, con su árbol.
- No tocar los datos del usuario del pendrive. Pedir permiso antes de descargar modelos.
- Sin tema claro: el usuario no lo quiere.
- Al añadir una función, actualizar `manual.html` y las novedades (`NEWS` en index.html).
- **Todo el código va comentado en castellano**: una línea encima de cada función, endpoint, ventana y bloque de estilos que diga qué hace, más comentarios dentro donde algo no sea evidente. En `server.ps1`, comentarios sin tildes.
