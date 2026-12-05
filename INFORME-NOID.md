# Prueba NOID: Claude Opus 5.5 frente a modelo local

**Fecha:** 4 de diciembre de 2026
**Prueba:** el mismo prompt a los dos: un juego de romper ladrillos en un solo `index.html` (canvas, sin librerías), con pantallas de inicio, pausa y fin, HUD, vidas, rebote según el punto de impacto y velocidad independiente de los Hz del monitor. El prompt está en [`LocalNOID/prompt.txt`](LocalNOID/prompt.txt).

| | Claude | Local |
|---|---|---|
| Modelo | Claude Opus 5.5 (Claude Code, plan Pro) | Qwen3.6-35B-A3B UD-IQ4_XS (16,5 GB) con `usbrain` |
| Equipo | Nube | RX 570 de 8 GB (Vulkan) + 28 GB de RAM |
| Carpeta | [`ClaudeNOID/`](ClaudeNOID/) | [`LocalNOID/`](LocalNOID/) |

## Resultado

| | Claude | Local |
|---|---|---|
| Tamaño | 445 líneas (JS: 313) | 621 líneas (JS: 408) |
| Tiempo | 1 min 55 s de cálculo · 8 min 15 s en total | Sin medir de forma fiable (ver abajo) |
| Coste | ≈ 0,78 $ en cupo del plan Pro | 0 € |
| Sintaxis del JS (`node --check`) | OK | OK |
| Errores en la consola del navegador | Ninguno | Ninguno |
| Pantallas: inicio, juego, pausa y final | ✅ | ✅ |
| HUD: puntos, vidas, Pausa y Salir | ✅ | ✅ |
| Pausa con P / Esc y fondo semitransparente | ✅ | ✅ |
| Bloques (mínimo 5 × 8) con puntos por fila | ✅ 6 × 10 | ✅ |
| Paleta con teclado y ratón, sin salirse | ✅ | ✅ |
| Ángulo según el punto de impacto en la paleta | ✅ hasta 60º | ✅ hasta 60º |
| **Velocidad independiente de los Hz (`deltaTime`)** | ✅ | ❌ |
| **Colisión precisa con los bloques** | ✅ | ⚠️ básica |
| Saque con espacio, clic o al pasar 1 s | ✅ los tres | ⚠️ solo espacio o clic (el prompt lo deja elegir) |
| **Nota** | **9 / 10** | **6,5 / 10** |

## Fallos del modelo local

1. **Incumple un requisito explícito: la velocidad depende de los Hz.** Calcula `deltaTime` pero `update()` no lo usa: la bola y la paleta avanzan un paso fijo por fotograma. A 144 Hz el juego va unas 2,4 veces más rápido que a 60 Hz.
2. **Colisión con los bloques simplificada.** Solo comprueba si el centro de la bola está dentro del ladrillo y siempre invierte la velocidad vertical:
   - un golpe lateral rebota mal;
   - si toca dos ladrillos en el mismo fotograma, invierte la dirección dos veces y puede colarse.
3. **Las paredes no recolocan la bola**: puede quedarse temblando pegada a un borde.
4. Menor: el clic en el botón de pausa también cuenta como "clic para lanzar".

**A su favor**: el código es limpio y completo, sin trozos omitidos. Añade de su cosecha que la bola acelere un 2 % en cada golpe.

## Puntos fuertes de Claude

- Colisión real círculo-rectángulo: saca la bola por el lado de menor penetración y rebota en el eje correcto.
- Avanza la bola en subpasos para que no atraviese bloques aunque un fotograma sea largo, y rompe como mucho un bloque por subpaso.
- Limita `deltaTime` a 0,05 s para que la bola no dé un salto al volver a la pestaña.
- Chispas al romper bloques. Código comentado en castellano.
- **Se verificó a sí mismo**: simuló dos partidas sin pantalla (una ganando con 2.100 puntos y otra perdiendo) antes de darlo por terminado.

## Sobre el tiempo del modelo local

El CLI mostró "unos 15 s", pero **no es creíble como tiempo total**:

- El juego tiene unos 21 KB, que son **≈ 6.000 tokens** escritos.
- Este tipo de modelo MoE escribe a unos 7–10 tokens/s en este equipo. Solo escribir el archivo lleva **10–15 minutos**. Hacerlo en 15 s exigiría unos 400 tokens/s.
- Lo más probable es que esos 15 s sean el último turno: el contador de usbrain mide cada respuesta, no la tarea entera.
- Las fechas de los archivos tampoco lo aclaran: el prompt se guardó a las 16:18 y el juego a las 17:28, pero entre medias hubo cancelaciones y reintentos.

**Para la próxima**: medir el tiempo de toda la tarea desde fuera, por ejemplo con `Measure-Command { usbrain -p --auto ... }`, y guardar la salida completa, como hizo la transcripción de Claude.

## Conclusiones

- **El aspecto es casi igual**: los dos tienen un estilo neón limpio y en las capturas se parecen mucho. A simple vista los dos "funcionan".
- **La diferencia está en lo que no se ve**: la robustez de la física y el cumplimiento de los requisitos técnicos. El local falla justo en lo que aparece jugando o en otro monitor.
- **Para delegar en el modelo local es buena señal**: genera una base completa y aceptable. Con una revisión dirigida de 3 puntos concretos quedaría al nivel de Claude, y eso cuesta mucho menos cupo que escribir el juego entero.
- **Pendiente**: tercera prueba (`ClaudeLocalNOID/`), con Claude delegando partes en `usbrain -p`, para medir cuánto cupo ahorra y si mantiene la calidad.
