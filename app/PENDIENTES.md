# USBrain · Pendientes

Última revisión: 3 de diciembre de 2026.

## En curso

- [ ] **Prueba de calidad con Qwen3-Coder-30B**: repetir el resumen de Cuarentena con `usbrain` y compararlo con Claude.
  El modelo está en `C:\Modelos` (17,7 GB). Con la RX 570 y 28 GB de RAM escribe a ~7 t/s.
- [ ] Según el resultado, actualizar el manual (sección Terminal, "¿Qué modelo uso?").

## Pendrive de 128 GB

- [ ] Comprobar que esté en exFAT o NTFS (en FAT32 no caben archivos de más de 4 GB) y medir su velocidad de lectura.
- [ ] Copiar todo el contenido de `E:\` a la raíz del pendrive nuevo y meter varios modelos potentes.
- [ ] Dejar el pendrive de 32 GB como copia de seguridad y versión ligera, con modelos pequeños para PCs con poca RAM.

## Motor y modelos desde la propia app

Ya existen `/api/kobold/latest` y `/api/kobold/update`, y la descarga de modelos de Hugging Face (`/api/hf/*`). Lo que sigue amplía eso.

- [ ] Al arrancar, comprobar si existe `koboldcpp.exe` y, si falta, ofrecer descargarlo con barra de progreso.
  Versión fija (1.125.1, sin CUDA, ~89 MB) desde las Releases oficiales, comprobando su huella.
- [ ] Ajustes: versión instalada y botón "Buscar actualización" (nunca se actualiza sola).
- [ ] Detectar el equipo (gráfica, memoria de vídeo, RAM, AVX2):
  - NVIDIA: ofrecer la versión CUDA (más rápida, pero mucho más grande).
  - Procesador sin AVX2: arrancar con `--noavx2` / `--failsafe`.
  - Marcar qué modelos caben en ese PC.
- [ ] Descargar los modelos recomendados desde la app (lista con URL, tamaño, sha256 y uso), mostrando el espacio libre.
- Decidido: seguir con KoboldCpp y no cambiar a llama-server, porque perderíamos la transcripción de voz y los endpoints perf y abort.

## Repositorio en GitHub (solo código)

- [ ] Estructura: `app/`, `cli/`, `modelos.json`, `README.md`, `LICENSE`, `.gitignore`.
- [ ] `.gitignore`: modelos `.gguf`, `koboldcpp.exe`, `bin/`, `target/`, `chats/`, `perfiles/`, `plantillas/`, `proyectos/`, `copias/` y `config.json`.
  Subir un `config.example.json` vacío en lugar de `config.json`.
- [ ] Elegir la licencia (MIT o AGPL).
- [ ] Revisar que no haya rutas personales ni claves en el código.
- [ ] Releases con zip de la app y `usbrain.exe` ya compilado.

## Delegar en la IA local para ahorrar tokens de Claude (definido, sin hacer)

Idea: que Claude Code mande al modelo local las tareas sencillas o repetitivas, y solo lea el resultado.

- [ ] **Dónde ahorra de verdad**: tareas que obligan a Claude a leer mucho y devolver poco.
  - Resumir un log, una salida de tests o un documento largo.
  - Buscar algo concreto en muchos archivos y contestar con la lista de sitios.
  - Escribir código repetitivo: traducciones, comentarios, datos de prueba, renombrados masivos.
  - Primera pasada de revisión ("¿hay algo raro aquí?") antes de que Claude mire.
- [ ] **Cómo se conecta**, de más simple a más completo:
  1. Modo de un solo uso en el CLI: `usbrain -p "tarea"` hace la tarea, imprime el resultado y sale (sin preguntas; con `--auto` si debe tocar archivos).
     Claude lo llama con su herramienta Bash.
  2. Una nota en el `CLAUDE.md` del proyecto, o una skill, que diga a Claude cuándo delegar y que revise siempre lo que vuelve.
  3. Servidor MCP en usbrain (`usbrain --mcp`) con herramientas como `delegar(tarea, archivos)` y `resumir(archivo)`: Claude las ve como suyas.
- [ ] **Límites**:
  - El modelo local es más flojo y lento (7–18 t/s aquí). Solo compensa si la tarea es fácil y la salida es corta o fácil de comprobar.
  - Claude debe verificar el resultado; si falla, lo hace él (se pierde algo de tiempo, no de calidad).
  - Si el motor no está cargado, el primer uso tarda lo que tarde en cargar el modelo.
- [ ] **Medir**: comparar los tokens de una misma tarea con y sin delegar antes de darlo por bueno.

## Mascota IA en una esquina

- [ ] Ventana sin fondo y siempre encima. Se puede arrastrar; un clic abre el chat y otro la pausa.
- [ ] Aspecto: un cuadrado redondeado del cian de USBrain con dos ojos que parpadean y siguen al ratón.
  Debajo, una franja tipo pantalla LED con el texto en desplazamiento horizontal.
- [ ] Expresiones según su estado: pensando, con un consejo o en pausa.
- [ ] Ve la pantalla con capturas periódicas (cada 30–60 s o cuando se le pida) analizadas por Gemma E4B, que tiene visión.
  Las capturas no se guardan ni salen del PC.
- [ ] Hacerla en PowerShell con WPF, sin instalar nada; la alternativa es Rust.
