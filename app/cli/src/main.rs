// USBrain CLI: agente de terminal (tipo Claude Code) con el modelo local del pendrive.
// Uso, desde la carpeta del proyecto:  usbrain [--model nemotron] [--auto] ["orden inicial"]
// Solo trabaja dentro de la carpeta donde se abre y pide permiso antes de cambiar archivos o ejecutar comandos.
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// Dirección del motor KoboldCpp
const K: &str = "http://127.0.0.1:5001";
// Dirección del servidor de la app (si está abierta, el CLI carga los modelos a través de ella)
const APP: &str = "http://127.0.0.1:8080";
// Carpetas que nunca se listan ni se buscan (dependencias, compilados, control de versiones)
const SKIP: &[&str] = &[".git", ".svn", "node_modules", ".godot", ".import", ".vs", ".vscode", ".idea", "bin", "obj", "__pycache__", ".venv", "venv", "dist", "build", "target", "Library", "Temp"];
// Notas del proyecto que se meten en el contexto inicial, en este orden
const CTX_FILES: &[&str] = &["CLAUDE.md", "AGENTS.md", "USBRAIN.md", "README.md"];
// PID del motor que ha arrancado este CLI (0 = ninguno); se cierra al salir o con Ctrl+C
static CHILD_PID: AtomicU32 = AtomicU32::new(0);

// --- Consola de Windows: colores, UTF-8, teclas y cerrar el motor con Ctrl+C ---
#[repr(C)]
#[derive(Default)]
// Información de la ventana de la consola (solo usamos el ancho)
struct Csbi { size: [i16; 2], cursor: [i16; 2], attr: u16, win: [i16; 4], max: [i16; 2] }
// Funciones de Windows para la consola
#[link(name = "kernel32")]
extern "system" {
    // Identificador de la entrada (-10) o la salida (-11) estándar
    fn GetStdHandle(n: i32) -> isize;
    // Lee el modo de la consola; falla si no es una consola de verdad (entrada redirigida)
    fn GetConsoleMode(h: isize, m: *mut u32) -> i32;
    // Cambia el modo de la consola (el bit 4 activa los colores ANSI)
    fn SetConsoleMode(h: isize, m: u32) -> i32;
    // Página de códigos de salida (65001 = UTF-8, para tildes y símbolos)
    fn SetConsoleOutputCP(cp: u32) -> i32;
    // Registra la función que se llama al pulsar Ctrl+C o cerrar la ventana
    fn SetConsoleCtrlHandler(f: Option<unsafe extern "system" fn(u32) -> i32>, add: i32) -> i32;
    // Tamaño y posición de la ventana de la consola
    fn GetConsoleScreenBufferInfo(h: isize, i: *mut Csbi) -> i32;
    // Mira (sin sacarlas) las teclas pendientes de la consola
    fn PeekConsoleInputW(h: isize, b: *mut InRec, n: u32, read: *mut u32) -> i32;
}
// Teclado sin esperar a Enter (de msvcrt, la biblioteca C de Windows)
extern "C" {
    // ¿Hay alguna tecla pulsada pendiente de leer?
    fn _kbhit() -> i32;
    // Lee una tecla sin mostrarla ni esperar a Enter
    fn _getch() -> i32;
}
// Ctrl+C o cierre de la ventana: restaura el cursor y los colores y cierra el motor que arrancamos
unsafe extern "system" fn on_ctrl(_: u32) -> i32 {
    print!("\x1b[0m\x1b[?25h");
    kill_started();
    0 // y que Windows cierre el programa como siempre
}
// Cierra el motor que arrancó este CLI, con su proceso hijo
fn kill_started() {
    let pid = CHILD_PID.swap(0, Ordering::SeqCst);
    if pid != 0 {
        // /T: koboldcpp.exe abre otro proceso dentro; hay que cerrar los dos
        let _ = Command::new("taskkill").args(["/F", "/T", "/PID", &pid.to_string()]).stdout(Stdio::null()).stderr(Stdio::null()).status();
    }
}
// ¿Se ha pulsado Esc? Vacía el resto de teclas pendientes
fn esc_pressed() -> bool {
    unsafe {
        while _kbhit() != 0 {
            if _getch() == 27 { return true; }
        }
    }
    false
}
// ¿Escribe una persona (consola) o llega la entrada por una tubería? Sin consola no hay menús
fn stdin_is_console() -> bool { let mut m = 0; unsafe { GetConsoleMode(GetStdHandle(-10), &mut m) != 0 } }
// Ancho de la ventana en columnas (100 si no se puede saber)
fn term_width() -> i32 {
    let mut i = Csbi::default();
    if unsafe { GetConsoleScreenBufferInfo(GetStdHandle(-11), &mut i) } != 0 { (i.win[2] - i.win[0] + 1) as i32 } else { 100 }
}
// Texto con un color o estilo ANSI (códigos como "1;36")
fn c(code: &str, t: &str) -> String { if plain() { t.to_string() } else { format!("\x1b[{code}m{t}\x1b[0m") } }
// Texto en color verdadero (RGB)
fn rgb(r: u8, g: u8, b: u8, t: &str) -> String { if plain() { t.to_string() } else { format!("\x1b[38;2;{r};{g};{b}m{t}\x1b[0m") } }
// Modo -p (lo usa otro programa, p. ej. Claude Code): sin colores, sin indicador giratorio y sin preguntas
static PLAIN: AtomicBool = AtomicBool::new(false);
fn plain() -> bool { PLAIN.load(Ordering::Relaxed) }
// Escribe una línea con color
fn say(code: &str, t: &str) { println!("{}", c(code, t)); }
// Fuerza que se vea lo escrito sin esperar al salto de línea
fn flush() { let _ = std::io::stdout().flush(); }
// Colores ANSI que usamos
const GRAY: &str = "90"; const CYAN: &str = "36"; const YEL: &str = "33"; const RED: &str = "31"; const GRN: &str = "32"; const WHITE: &str = "97";

// Lee lo que escribe el usuario; si se acaba la entrada (tubería), equivale a /exit.
// Un texto pegado de varias líneas llega como un solo mensaje: tras cada línea, si ya hay más teclas esperando, se siguen leyendo.
fn read_line() -> String {
    let mut s = String::new();
    if std::io::stdin().read_line(&mut s).unwrap_or(0) == 0 { return "/exit".into(); } // fin de entrada
    let mut lines = 1;
    while stdin_is_console() {
        std::thread::sleep(Duration::from_millis(60)); // lo pegado llega a ráfagas
        if !typed_ahead() { break; }
        if std::io::stdin().read_line(&mut s).unwrap_or(0) == 0 { break; }
        lines += 1;
    }
    if lines > 1 { say(GRAY, &format!("  ({lines} líneas pegadas)")); }
    s.trim().to_string()
}
// Registro de entrada de la consola (solo usamos los de teclado: tipo 1)
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct InRec { kind: u16, _pad: u16, down: i32, rep: u16, vk: u16, scan: u16, ch: u16, ctrl: u32 }
// ¿Hay teclas con texto esperando en la consola? (las de soltar tecla no cuentan: siempre queda la del último Enter)
fn typed_ahead() -> bool {
    let mut b = [InRec::default(); 256]; let mut n = 0u32;
    let ok = unsafe { PeekConsoleInputW(GetStdHandle(-10), b.as_mut_ptr(), 256, &mut n) != 0 };
    ok && b[..n as usize].iter().any(|r| r.kind == 1 && r.down != 0 && r.ch != 0)
}
// Número con puntos de miles al estilo español: 16384 -> "16.384"
fn miles(n: i64) -> String {
    let s = n.abs().to_string(); let mut out = String::new();
    for (i, ch) in s.chars().enumerate() { if i > 0 && (s.len() - i) % 3 == 0 { out.push('.'); } out.push(ch); }
    if n < 0 { format!("-{out}") } else { out }
}
// Barra de progreso de w caracteres para un porcentaje
fn bar(pct: i64, w: usize) -> String { let f = ((pct.clamp(0, 100) as usize) * w + 50) / 100; format!("{}{}", "█".repeat(f), "░".repeat(w - f)) }

// --- Logo ---
// Logo de bienvenida en letras grandes (versión corta si la ventana es estrecha)
fn banner() {
    const U: [&str; 6] = ["██╗   ██╗", "██║   ██║", "██║   ██║", "██║   ██║", "╚██████╔╝", " ╚═════╝ "];
    const S: [&str; 6] = ["███████╗", "██╔════╝", "███████╗", "╚════██║", "███████║", "╚══════╝"];
    const B: [&str; 6] = ["██████╗ ", "██╔══██╗", "██████╔╝", "██╔══██╗", "██████╔╝", "╚═════╝ "];
    const R: [&str; 6] = ["██████╗ ", "██╔══██╗", "██████╔╝", "██╔══██╗", "██║  ██║", "╚═╝  ╚═╝"];
    const A: [&str; 6] = [" █████╗ ", "██╔══██╗", "███████║", "██╔══██║", "██║  ██║", "╚═╝  ╚═╝"];
    const I: [&str; 6] = ["██╗", "██║", "██║", "██║", "██║", "╚═╝"];
    const N: [&str; 6] = ["███╗   ██╗", "████╗  ██║", "██╔██╗ ██║", "██║╚██╗██║", "██║ ╚████║", "╚═╝  ╚═══╝"];
    println!();
    if term_width() < 60 { println!("  {}{}  {}", c("1;97", "USB"), c("1;36", "rain"), c(GRAY, "· terminal")); return; }
    // el bloque lleno en color vivo y la sombra más apagada, como el logo: USB blanco, RAIN cian
    let paint = |t: &str, main: (u8, u8, u8), dim: (u8, u8, u8)| -> String {
        t.chars().map(|ch| if ch == '█' { rgb(main.0, main.1, main.2, "█") } else if ch == ' ' { " ".into() } else { rgb(dim.0, dim.1, dim.2, &ch.to_string()) }).collect()
    };
    for r in 0..6 {
        let k = r as u8; // degradado de arriba abajo
        let usb = format!("{}{}{}", U[r], S[r], B[r]); let rain = format!("{}{}{}{}", R[r], A[r], I[r], N[r]);
        println!("  {} {}", paint(&usb, (255 - k * 6, 255 - k * 6, 255 - k * 4), (110, 116, 124)), paint(&rain, (90 - k * 10, 215 - k * 12, 255 - k * 8), (20, 92, 130)));
    }
    println!("  {}", c(GRAY, &format!("P E R S O N A L   A I   S U I T E   ·   terminal {}", env!("CARGO_PKG_VERSION"))));
    println!();
}

// --- Indicador de actividad (gira mientras el modelo piensa o un comando trabaja) ---
// Indicador giratorio en un hilo aparte, con un texto que se puede cambiar mientras gira
struct Spin { on: Arc<AtomicBool>, msg: Arc<Mutex<String>>, h: Option<JoinHandle<()>> }
impl Spin {
    // Empieza a girar con el texto indicado
    fn start(m: &str) -> Spin {
        let on = Arc::new(AtomicBool::new(true)); let msg = Arc::new(Mutex::new(m.to_string()));
        if plain() { return Spin { on, msg, h: None }; } // en modo -p no se pinta (ensuciaría la salida)
        let (o, ms) = (on.clone(), msg.clone());
        let h = std::thread::spawn(move || {
            let fr = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏']; let t0 = Instant::now(); let mut i = 0;
            print!("\x1b[?25l");
            while o.load(Ordering::SeqCst) {
                let m = ms.lock().map(|x| x.clone()).unwrap_or_default();
                print!("\r\x1b[2K  {} {}", c(CYAN, &fr[i % fr.len()].to_string()), c(GRAY, &format!("{m} · {} s · Esc para parar", t0.elapsed().as_secs())));
                flush(); i += 1;
                std::thread::sleep(Duration::from_millis(90));
            }
            print!("\r\x1b[2K\x1b[?25h"); flush();
        });
        Spin { on, msg, h: Some(h) }
    }
    // ¿Sigue girando?
    fn running(&self) -> bool { self.h.is_some() }
    // Cambia el texto mientras gira
    fn set(&self, m: String) { if let Ok(mut x) = self.msg.lock() { *x = m; } }
    // Para, borra la línea y vuelve a mostrar el cursor
    fn stop(&mut self) { self.on.store(false, Ordering::SeqCst); if let Some(h) = self.h.take() { let _ = h.join(); } }
}
// Si se olvida pararlo, se para solo al salir de la función
impl Drop for Spin { fn drop(&mut self) { self.stop(); } }

// --- Fecha sin dependencias (UTC) ---
// Fecha y hora actuales (UTC) a partir de los segundos desde 1970: (año, mes, día, segundos del día)
fn now_parts() -> (i64, u32, u32, u64) {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let days = (secs / 86400) as i64; let z = days + 719468; let era = z.div_euclid(146097); let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153; let d = (doy - (153 * mp + 2) / 5 + 1) as u32; let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + if m <= 2 { 1 } else { 0 }, m, d, secs % 86400)
}
// Fecha de hoy: 2026-12-04
fn today() -> String { let (y, m, d, _) = now_parts(); format!("{y}-{m:02}-{d:02}") }
// Fecha y hora para nombres de archivo: 2026-12-04-131500
fn stamp() -> String { let (y, m, d, s) = now_parts(); format!("{y}-{m:02}-{d:02}-{:02}{:02}{:02}", s / 3600, s / 60 % 60, s % 60) }

// --- HTTP ---
// Cliente HTTP con un tiempo máximo de espera de t segundos
fn agent(t: u64) -> ureq::Agent { ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(2)).timeout_read(Duration::from_secs(t)).build() }
// GET que devuelve JSON, o None si falla
fn get_json(url: &str, t: u64) -> Option<Value> { agent(t).get(url).call().ok()?.into_string().ok().and_then(|s| serde_json::from_str(&s).ok()) }
// Nombre del modelo cargado en el motor, o None si el motor no está en marcha
fn loaded_name() -> Option<String> { get_json(&format!("{K}/api/v1/model"), 2).and_then(|v| v["result"].as_str().map(|x| x.trim_start_matches("koboldcpp/").to_string())) }
// ¿Está el motor en marcha con un modelo?
fn kobold_up() -> bool { loaded_name().is_some() }

// --- Modelos y motor: como lo haría la app ---
// Un modelo que se puede levantar: id para la app, nombre de archivo, ruta y tamaño
struct Model { id: String, name: String, path: PathBuf, gb: f64 }
// Nombre sin la extensión .gguf
fn short(n: &str) -> String { n.trim_end_matches(".gguf").to_string() }
// Raíz del pendrive, calculada desde la posición del ejecutable
fn root() -> PathBuf {
    // usbrain.exe está en <pendrive>\app\bin
    let exe = std::env::current_exe().unwrap_or_default();
    exe.parent().and_then(|p| p.parent()).and_then(|p| p.parent()).map(|p| p.to_path_buf()).unwrap_or_default()
}
// Lee config.json de la raíz (aguanta el BOM); {} si no existe
fn config(root: &Path) -> Value {
    std::fs::read(root.join("config.json")).ok().and_then(|b| {
        let b = if b.starts_with(&[0xEF, 0xBB, 0xBF]) { b[3..].to_vec() } else { b };
        serde_json::from_slice(&b).ok()
    }).unwrap_or(json!({}))
}
// Nombre del archivo de una ruta
fn fname(p: &Path) -> String { p.file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default() }
// La misma lista que la app: primero el pendrive, luego las carpetas del PC elegidas en ella
fn models(root: &Path, cfg: &Value, app: Option<&Value>) -> Vec<Model> {
    if let Some(st) = app {
        return st["models"].as_array().cloned().unwrap_or_default().iter()
            .filter(|m| matches!(m["source"].as_str(), Some("usb") | Some("pc")))
            .map(|m| Model { id: m["id"].as_str().unwrap_or("").into(), name: m["name"].as_str().unwrap_or("").into(), path: PathBuf::from(m["path"].as_str().unwrap_or("")), gb: m["gb"].as_f64().unwrap_or(0.0) })
            .collect();
    }
    let mut out = vec![];
    let ok = |n: &str| { let n = n.to_lowercase(); n.ends_with(".gguf") && !n.starts_with("mmproj") && !n.starts_with("mtp") };
    let gb = |p: &Path| std::fs::metadata(p).map(|m| (m.len() as f64 / 1073741824.0 * 10.0).round() / 10.0).unwrap_or(0.0);
    if let Ok(rd) = std::fs::read_dir(root.join("modelos")) {
        let mut v: Vec<_> = rd.flatten().map(|e| e.path()).filter(|p| p.is_file() && ok(&fname(p))).collect();
        v.sort();
        for p in v { let n = fname(&p); out.push(Model { id: n.clone(), name: n, gb: gb(&p), path: p }); }
    }
    // Recorre una carpeta del PC hasta 5 niveles de profundidad
    fn walk(d: &Path, depth: u32, acc: &mut Vec<PathBuf>) {
        if depth > 5 { return; }
        if let Ok(rd) = std::fs::read_dir(d) { for e in rd.flatten() { let p = e.path(); if p.is_dir() { walk(&p, depth + 1, acc) } else { acc.push(p) } } }
    }
    for d in cfg["modelDirs"].as_array().cloned().unwrap_or_default() {
        let d = PathBuf::from(d.as_str().unwrap_or(""));
        if !d.is_dir() { continue; }
        let mut acc = vec![]; walk(&d, 0, &mut acc); acc.sort();
        for p in acc { if ok(&fname(&p)) { out.push(Model { id: p.to_string_lossy().into(), name: fname(&p), gb: gb(&p), path: p }); } }
    }
    out
}
// Menú de modelos con flechas, Enter, Esc o el número; devuelve el elegido o None
fn menu(list: &[Model], def: usize, cur: Option<usize>) -> Option<usize> {
    println!("  {}  {}", c("1;97", "¿Qué modelo levanto?"), c(GRAY, "↑↓ elegir · Enter levantar · Esc salir"));
    let n = list.len(); let mut sel = def;
    let draw = |sel: usize, first: bool| {
        if !first { print!("\x1b[{n}A"); }
        for (i, m) in list.iter().enumerate() {
            let name: String = short(&m.name).chars().take(46).collect();
            let size = if m.gb > 0.0 { format!("{:.1} GB", m.gb).replace('.', ",") } else { String::new() };
            let tag = if Some(i) == cur { "  ● levantado" } else if i == def { "  ★ el último" } else { "" };
            let line = format!("{:>2}  {:<46} {:>7}", i + 1, name, size);
            if i == sel { print!("\r\x1b[2K  {} {}{}\n", c("1;36", "❯"), c("1;97", &line), c(CYAN, tag)); }
            else { print!("\r\x1b[2K    {}{}\n", c(GRAY, &line), c(GRAY, tag)); }
        }
        flush();
    };
    print!("\x1b[?25l"); draw(sel, true);
    let r = loop {
        let k = unsafe { _getch() };
        match k {
            13 => break Some(sel),
            27 | 3 => break None,
            0 | 224 => { let k2 = unsafe { _getch() }; if k2 == 72 { sel = if sel == 0 { n - 1 } else { sel - 1 } } if k2 == 80 { sel = (sel + 1) % n } }
            x if (49..=57).contains(&x) && ((x - 49) as usize) < n => { sel = (x - 49) as usize; draw(sel, false); break Some(sel); }
            _ => {}
        }
        draw(sel, false);
    };
    print!("\x1b[?25h"); println!(); r
}
// Recuerda el último modelo usado (a través de la app si está abierta, o en config.json)
fn save_last(root: &Path, id: &str, via_app: bool) {
    let cfg = config(root);
    if cfg["settings"]["rememberModel"] == json!(false) { return; }
    if via_app { let _ = agent(5).put(&format!("{APP}/api/settings")).send_string(&json!({ "lastModel": id }).to_string()); return; }
    let mut cfg = cfg;
    if !cfg.is_object() { return; }
    if !cfg["settings"].is_object() { cfg["settings"] = json!({}); }
    cfg["settings"]["lastModel"] = json!(id);
    if let Ok(t) = serde_json::to_string_pretty(&cfg) { let _ = std::fs::write(root.join("config.json"), t); }
}
// Elige (con menú si hace falta) y levanta el modelo. Devuelve su nombre. Err("") = el usuario ha cancelado.
fn ensure_model(want: &str, interactive: bool, force_menu: bool) -> Result<String, String> {
    let cur = loaded_name();
    if !force_menu && want.is_empty() { if let Some(n) = &cur { return Ok(n.clone()); } }
    let root = root(); let cfg = config(&root); let st = get_json(&format!("{APP}/api/status"), 3);
    let list = models(&root, &cfg, st.as_ref());
    if list.is_empty() { return Err("No hay modelos en la carpeta modelos del pendrive (ni en las carpetas del PC elegidas en la app).".into()); }
    let cur_i = cur.as_ref().and_then(|n| list.iter().position(|m| short(&m.name) == *n || m.name == *n));
    let last = cfg["settings"]["lastModel"].as_str().unwrap_or("");
    let def = if !want.is_empty() {
        list.iter().position(|m| m.name.to_lowercase().contains(&want.to_lowercase())).ok_or(format!("No encuentro ningún modelo que se llame \"{want}\"."))?
    } else { cur_i.or(list.iter().position(|m| !last.is_empty() && (m.id == last || m.name == last))).unwrap_or(0) };
    let i = if want.is_empty() && interactive && (list.len() > 1 || force_menu) { menu(&list, def, cur_i).ok_or(String::new())? } else { def };
    if Some(i) == cur_i { return Ok(cur.unwrap_or_default()); }
    let m = &list[i];
    save_last(&root, &m.id, st.is_some());
    if st.is_some() { load_via_app(m)?; } else { load_own(&root, &cfg, m)?; }
    Ok(loaded_name().unwrap_or(short(&m.name)))
}
// Línea de progreso mientras se carga un modelo
fn progress(name: &str, pct: i64, secs: u64, approx: bool) {
    if plain() { return; }
    print!("\r\x1b[2K  {} {} {} {}", c(GRAY, "Levantando"), c(WHITE, &short(name)), c(CYAN, &bar(pct, 24)),
        c(GRAY, &format!("{}{pct} % · {secs} s", if approx { "≈" } else { "" })));
    flush();
}
// Pide a la app que cargue el modelo y sigue su progreso con /api/status
fn load_via_app(m: &Model) -> Result<(), String> {
    // La app está abierta: se le pide que lo levante ella (así lo ve y lo comparte)
    agent(10).post(&format!("{APP}/api/load")).send_string(&json!({ "model": m.id }).to_string()).map_err(|e| format!("La app no ha podido levantar el modelo: {e}"))?;
    let t0 = Instant::now(); print!("\x1b[?25l");
    let r = loop {
        std::thread::sleep(Duration::from_millis(700));
        let Some(st) = get_json(&format!("{APP}/api/status"), 3) else { break Err("La app se ha cerrado mientras levantaba el modelo.".to_string()) };
        match st["state"].as_str() {
            Some("ready") => { progress(&m.name, 100, t0.elapsed().as_secs(), false); break Ok(()); }
            Some("error") => break Err("El motor se ha cerrado al cargar el modelo (quizá no cabe en memoria). Prueba con otro.".into()),
            _ => progress(&m.name, st["pct"].as_i64().unwrap_or(0), t0.elapsed().as_secs(), false),
        }
    };
    print!("\x1b[?25h"); println!(); r
}
// Arranca koboldcpp.exe con los mismos argumentos que usaría la app y espera a que responda
fn load_own(root: &Path, cfg: &Value, m: &Model) -> Result<(), String> {
    // La app no está abierta: el motor se arranca con los mismos ajustes que usaría ella
    if CHILD_PID.load(Ordering::SeqCst) != 0 {
        kill_started();
        let t0 = Instant::now(); while kobold_up() && t0.elapsed() < Duration::from_secs(15) { std::thread::sleep(Duration::from_millis(300)); }
    }
    if kobold_up() { return Err("Ya hay otro modelo levantado fuera de esta terminal (¿otra ventana con usbrain?). Ciérralo antes de cambiar.".into()); }
    let set = &cfg["settings"];
    let ctx = set["ctx"].as_i64().unwrap_or(16384); let gpu = set["gpu"].as_i64().unwrap_or(-1);
    let mut a: Vec<String> = vec!["--model".into(), m.path.to_string_lossy().into(), "--usevulkan".into(), "--gpulayers".into(), gpu.to_string(),
        "--contextsize".into(), ctx.to_string(), "--port".into(), "5001".into(), "--quiet".into(), "--nommap".into()];
    // visión: mmproj-<modelo>*.gguf junto al modelo (en carpetas del PC vale cualquier mmproj de la carpeta), igual que la app
    let base = strip_quant(&m.name); let dir = m.path.parent().unwrap_or(Path::new("."));
    let mms: Vec<PathBuf> = std::fs::read_dir(dir).map(|rd| rd.flatten().map(|e| e.path()).collect()).unwrap_or_default();
    let mm = mms.iter().find(|p| { let n = fname(p).to_lowercase(); n.starts_with(&format!("mmproj-{}", base.to_lowercase())) && n.ends_with(".gguf") })
        .or_else(|| if m.id != m.name { mms.iter().find(|p| { let n = fname(p).to_lowercase(); n.starts_with("mmproj") && n.ends_with(".gguf") }) } else { None });
    if let Some(p) = mm { a.push("--mmproj".into()); a.push(p.to_string_lossy().into()); }
    if let Some(w) = std::fs::read_dir(root.join("modelos").join("whisper")).ok().and_then(|rd| rd.flatten().map(|e| e.path()).find(|p| p.extension().map_or(false, |x| x == "bin"))) {
        a.push("--transcribemodel".into()); a.push(w.to_string_lossy().into());
    }
    use std::os::windows::process::CommandExt;
    let mut child = Command::new(root.join("koboldcpp.exe")).args(&a).current_dir(root).creation_flags(0x08000000) // sin ventana
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().map_err(|e| format!("No se ha podido arrancar koboldcpp.exe: {e}"))?;
    CHILD_PID.store(child.id(), Ordering::SeqCst);
    // ponytail: progreso estimado con la velocidad del pendrive (~34 MB/s); si el modelo ya está en la memoria del PC, termina antes
    let est = (m.gb * 1024.0 / 34.0).max(5.0); let t0 = Instant::now(); print!("\x1b[?25l");
    let r = loop {
        if kobold_up() { progress(&m.name, 100, t0.elapsed().as_secs(), false); break Ok(()); }
        if let Ok(Some(_)) = child.try_wait() { CHILD_PID.store(0, Ordering::SeqCst); break Err("El motor se ha cerrado al cargar el modelo (quizá no cabe en memoria). Prueba con otro.".into()); }
        let pct = ((t0.elapsed().as_secs_f64() / est) * 100.0).min(99.0) as i64;
        progress(&m.name, pct, t0.elapsed().as_secs(), true);
        std::thread::sleep(Duration::from_millis(700));
    };
    print!("\x1b[?25h"); println!(); r
}
// Nombre del modelo sin la cuantización, para encontrar su mmproj (visión)
fn strip_quant(name: &str) -> String {
    // gemma-4-E4B-it-Q4_0.gguf -> gemma-4-E4B-it (como el patrón de la app)
    let n = name.trim_end_matches(".gguf");
    let parts: Vec<&str> = n.split('-').collect();
    let mut k = parts.len();
    while k > 1 {
        let p = parts[k - 1].to_uppercase();
        let quant = p == "UD" || p == "BF16" || p == "F16" || p == "F32" || ((p.starts_with('Q') || p.starts_with("IQ")) && p.chars().any(|ch| ch.is_ascii_digit()));
        if quant { k -= 1 } else { break }
    }
    parts[..k].join("-")
}

// --- Rutas: nunca fuera de la carpeta del proyecto ---
// El proyecto: carpeta de trabajo, raíz del pendrive, modo automático y carpeta de copias de esta sesión
struct Proj { here: PathBuf, root: PathBuf, auto: bool, backup: Option<PathBuf> }
impl Proj {
    // Convierte una ruta del modelo en una ruta real, rechazando cualquier cosa fuera de la carpeta del proyecto
    fn resolve(&self, r: &str) -> Result<PathBuf, String> {
        if r.trim().is_empty() { return Err("Falta la ruta.".into()); }
        let mut p = self.here.clone();
        for comp in Path::new(&r.replace('/', "\\")).components() {
            match comp {
                Component::Normal(x) => p.push(x),
                Component::ParentDir => { if !p.pop() || !p.starts_with(&self.here) { return Err(format!("La ruta '{r}' está fuera de la carpeta del proyecto.")); } }
                Component::CurDir => {}
                _ => return Err(format!("La ruta '{r}' está fuera de la carpeta del proyecto.")),
            }
        }
        if !p.starts_with(&self.here) { return Err(format!("La ruta '{r}' está fuera de la carpeta del proyecto.")); }
        Ok(p)
    }
    // Ruta relativa al proyecto, con barras /
    fn rel(&self, p: &Path) -> String { p.strip_prefix(&self.here).map(|x| x.to_string_lossy().replace('\\', "/")).unwrap_or_else(|_| p.to_string_lossy().into()) }
    // Todos los archivos del proyecto (máximo 2000), sin las carpetas de SKIP
    fn files(&self, dir: &Path) -> Vec<PathBuf> {
        // Recorrido recursivo ordenado
        fn walk(d: &Path, acc: &mut Vec<PathBuf>) {
            if acc.len() >= 2000 { return; }
            let mut v: Vec<_> = match std::fs::read_dir(d) { Ok(rd) => rd.flatten().map(|e| e.path()).collect(), Err(_) => return };
            v.sort();
            for p in v {
                if p.is_dir() { if !SKIP.iter().any(|s| fname(&p).eq_ignore_ascii_case(s)) { walk(&p, acc) } } else if acc.len() < 2000 { acc.push(p) }
            }
        }
        let mut acc = vec![]; walk(dir, &mut acc); acc
    }
    // Copia un archivo a copias\cli\<fecha>-<proyecto> antes de cambiarlo (una carpeta por sesión)
    fn backup(&mut self, p: &Path) {
        if !p.is_file() { return; }
        let dir = self.backup.get_or_insert_with(|| self.root.join("copias").join("cli").join(format!("{}-{}", stamp(), fname(&self.here)))).clone();
        let dst = dir.join(self.rel(p).replace('/', "\\"));
        if let Some(par) = dst.parent() { let _ = std::fs::create_dir_all(par); }
        let _ = std::fs::copy(p, dst);
    }
}
// Texto de un archivo y cómo estaba guardado, para volver a guardarlo igual
struct Text { text: String, bom: bool, crlf: bool }
// Lee un archivo de texto (rechaza binarios), recordando si tenía BOM y saltos de línea de Windows
fn read_text(p: &Path) -> Result<Text, String> {
    let b = std::fs::read(p).map_err(|e| format!("No se puede leer: {e}"))?;
    if b.iter().take(8000).any(|&x| x == 0) { return Err("es un archivo binario: no se puede leer como texto.".into()); }
    let bom = b.starts_with(&[0xEF, 0xBB, 0xBF]);
    let text = String::from_utf8_lossy(if bom { &b[3..] } else { &b }).into_owned();
    let crlf = text.contains("\r\n");
    Ok(Text { text: text.replace("\r\n", "\n"), bom, crlf })
}
// Guarda un archivo con el mismo BOM y saltos de línea que tenía, después de hacer la copia de seguridad
fn save(proj: &mut Proj, p: &Path, text: &str, old: Option<&Text>) -> Result<(), String> {
    let mut t = text.replace("\r\n", "\n");
    if old.map_or(true, |o| o.crlf) { t = t.replace('\n', "\r\n"); } // archivos nuevos con saltos de Windows
    proj.backup(p);
    if let Some(par) = p.parent() { std::fs::create_dir_all(par).map_err(|e| e.to_string())?; }
    let mut bytes = if old.map_or(false, |o| o.bom) { vec![0xEF, 0xBB, 0xBF] } else { vec![] };
    bytes.extend_from_slice(t.as_bytes());
    std::fs::write(p, bytes).map_err(|e| format!("No se ha podido guardar: {e}"))
}
// Recorta un texto largo a n caracteres y avisa al modelo de que falta el resto
fn clip(t: &str, n: usize) -> String {
    if t.chars().count() <= n { return t.into(); }
    let cut: String = t.chars().take(n).collect();
    format!("{cut}\n[... recortado: {} caracteres más. Pide un trozo concreto si lo necesitas.]", t.chars().count() - n)
}

// --- Diferencias y permiso, como en Claude Code ---
// Muestra un cambio en rojo y verde, como en Claude Code
fn show_diff(old: &str, new: &str) {
    let a: Vec<&str> = if old.is_empty() { vec![] } else { old.split('\n').collect() };
    let b: Vec<&str> = new.split('\n').collect();
    let mut h = 0; while h < a.len() && h < b.len() && a[h] == b[h] { h += 1; }
    let mut t = 0; while t < a.len() - h && t < b.len() - h && a[a.len() - 1 - t] == b[b.len() - 1 - t] { t += 1; }
    // ponytail: diff de un solo bloque (principio y final comunes); varios cambios separados se ven como uno grande
    if h > 0 { say(GRAY, &format!("    {:>4}   {}", h, a[h - 1])); }
    let del = &a[h..a.len() - t]; let add = &b[h..b.len() - t];
    for (i, l) in del.iter().take(40).enumerate() { println!("    {} {}", c(GRAY, &format!("{:>4}", h + i + 1)), c("31;48;2;60;20;20", &format!("- {l}"))); }
    if del.len() > 40 { say(RED, &format!("         ... y {} líneas quitadas más", del.len() - 40)); }
    for (i, l) in add.iter().take(60).enumerate() { println!("    {} {}", c(GRAY, &format!("{:>4}", h + i + 1)), c("32;48;2;20;50;25", &format!("+ {l}"))); }
    if add.len() > 60 { say(GRN, &format!("         ... y {} líneas nuevas más", add.len() - 60)); }
    if t > 0 && a.len() > t { say(GRAY, &format!("    {:>4}   {}", a.len() - t + 1, a[a.len() - t])); }
}
// Pide permiso: Enter o s = sí, n = no, t = sí a todo, o un texto con lo que hay que cambiar
fn approve(proj: &mut Proj, what: &str) -> Result<(), String> {
    if proj.auto { return Ok(()); }
    if plain() { return Err("Modo -p sin --auto: no se pueden cambiar archivos ni ejecutar comandos. Da el resultado como texto en la respuesta.".into()); }
    print!("  {}  {} ", c("1;33", what), c(GRAY, "[S]í · [n]o · [t]odo · o escribe qué cambiar ›"));
    flush();
    let r = read_line(); let l = r.to_lowercase();
    match l.as_str() {
        "" | "s" | "si" | "sí" | "y" | "yes" => Ok(()),
        "t" | "todo" => { proj.auto = true; say(YEL, "  Modo automático: ya no pregunto hasta que salgas (o escribe /auto)."); Ok(()) }
        "n" | "no" => Err("El usuario ha RECHAZADO esta acción. No la repitas; pregúntale qué quiere hacer.".into()),
        _ => Err(format!("El usuario ha RECHAZADO esta acción y dice: {r}")),
    }
}

// --- Herramientas ---
// Herramientas que se ofrecen al modelo (formato OpenAI)
fn tools() -> Value {
    let f = |name: &str, desc: &str, props: Value, req: Value| json!({ "type": "function", "function": { "name": name, "description": desc, "parameters": { "type": "object", "properties": props, "required": req } } });
    json!([
        f("listar_archivos", "Lista los archivos de una carpeta del proyecto (recursivo).", json!({ "carpeta": { "type": "string", "description": "Carpeta relativa; vacío = todo el proyecto" } }), json!([])),
        f("leer_archivo", "Lee un archivo de texto. Devuelve las líneas numeradas. Para archivos largos usa desde/hasta.", json!({ "ruta": { "type": "string" }, "desde": { "type": "integer" }, "hasta": { "type": "integer" } }), json!(["ruta"])),
        f("buscar_texto", "Busca un texto (sin distinguir mayúsculas) en todos los archivos del proyecto. Devuelve ruta:línea: contenido.", json!({ "texto": { "type": "string" } }), json!(["texto"])),
        f("editar_archivo", "Cambia un trozo de un archivo: sustituye el texto \"buscar\" (que debe aparecer UNA sola vez, copiado exacto del archivo) por \"reemplazar\". Lo mejor para cambios pequeños.", json!({ "ruta": { "type": "string" }, "buscar": { "type": "string" }, "reemplazar": { "type": "string" } }), json!(["ruta", "buscar", "reemplazar"])),
        f("escribir_archivo", "Crea un archivo nuevo o lo reemplaza entero con el contenido COMPLETO indicado.", json!({ "ruta": { "type": "string" }, "contenido": { "type": "string" } }), json!(["ruta", "contenido"])),
        f("ejecutar_comando", "Ejecuta un comando de PowerShell en la carpeta del proyecto (p. ej. git status, npm test, python main.py). Devuelve la salida. Máximo 2 minutos.", json!({ "comando": { "type": "string" } }), json!(["comando"]))
    ])
}
// Campo de texto de un JSON, o "" si no existe
fn s<'a>(a: &'a Value, k: &str) -> &'a str { a[k].as_str().unwrap_or("") }
// Los modelos pequeños escriben ".\test.ps1" sin escapar en JSON y "\t" llega como tabulador: se devuelve a "\t".
// En rutas, cualquier carácter de control es eso; en comandos solo \t \b \f (un salto de línea puede ser a propósito).
fn unescape_ctl(v: &str, all: bool) -> String {
    v.chars().map(|ch| match ch { '\t' => "\\t".into(), '\u{8}' => "\\b".into(), '\u{c}' => "\\f".into(), '\n' if all => "\\n".into(), '\r' if all => "\\r".into(), x => x.to_string() }).collect()
}
// Arregla los caracteres de control de los argumentos (ver unescape_ctl)
fn fix_args(mut a: Value) -> Value {
    for (k, all) in [("ruta", true), ("carpeta", true), ("comando", false)] {
        if let Some(v) = a[k].as_str() { let f = unescape_ctl(v, all); a[k] = json!(f); }
    }
    a
}
// Quita "   12→" o "   12  " del principio de cada línea si TODAS las líneas con texto lo llevan (el modelo copió la vista numerada)
fn strip_numbers(t: &str) -> String {
    let cut = |l: &str| -> Option<String> {
        let s = l.trim_start(); let d = s.len() - s.trim_start_matches(|ch: char| ch.is_ascii_digit()).len();
        if d == 0 { return None; }
        let rest = &s[d..];
        rest.strip_prefix('→').or_else(|| rest.strip_prefix("  ")).map(|x| x.to_string())
    };
    let lines: Vec<&str> = t.split('\n').collect();
    if lines.iter().filter(|l| !l.trim().is_empty()).all(|l| cut(l).is_some()) { lines.iter().map(|l| cut(l).unwrap_or_default()).collect::<Vec<_>>().join("\n") } else { t.to_string() }
}
// Busca las líneas comparándolas sin sangría; si salen en un solo sitio, pone el reemplazo con la sangría del archivo
fn fuzzy_replace(text: &str, find: &str, repl: &str) -> Result<Option<String>, String> {
    let (find, repl) = (strip_numbers(find), strip_numbers(repl));
    let fl: Vec<&str> = find.trim_matches('\n').split('\n').collect();
    if fl.iter().all(|l| l.trim().is_empty()) { return Ok(None); }
    let tl: Vec<&str> = text.split('\n').collect();
    let hits: Vec<usize> = (0..=tl.len().saturating_sub(fl.len())).filter(|&i| i + fl.len() <= tl.len() && fl.iter().enumerate().all(|(j, f)| tl[i + j].trim() == f.trim())).collect();
    if hits.len() > 1 { return Err("El texto a buscar aparece varias veces: incluye más líneas alrededor para que sea único.".into()); }
    let Some(&i) = hits.first() else { return Ok(None) };
    let ind = |l: &str| l.len() - l.trim_start().len();
    let file_ind = &tl[i][..ind(tl[i])]; let (fi, mi) = (ind(tl[i]), ind(fl[0]));
    let rl: Vec<&str> = repl.trim_matches('\n').split('\n').collect();
    let new_lines: Vec<String> = rl.iter().map(|r| {
        if r.trim().is_empty() { return String::new(); }
        let extra = ind(r).saturating_sub(mi);
        let extra = if mi > 0 && fi > 0 { (extra * fi + mi / 2) / mi } else { extra }; // 4 espacios del modelo -> 2 del archivo, etc.
        format!("{file_ind}{}{}", " ".repeat(extra), r.trim_start())
    }).collect();
    let mut out: Vec<String> = tl[..i].iter().map(|x| x.to_string()).collect();
    out.extend(new_lines); out.extend(tl[i + fl.len()..].iter().map(|x| x.to_string()));
    Ok(Some(out.join("\n")))
}
// Línea de acción: ▸ Leído archivo...
fn act(t: &str) { println!("  {} {}", c(CYAN, "▸"), t); }
// Ejecuta una herramienta pedida por el modelo; devuelve el texto que verá el modelo
fn run_tool(proj: &mut Proj, name: &str, a: &Value) -> Result<String, String> {
    match name {
        "listar_archivos" => {
            let d = if s(a, "carpeta").trim().is_empty() { proj.here.clone() } else { proj.resolve(s(a, "carpeta"))? };
            let f = proj.files(&d);
            act(&format!("Listado {} {}", c("1", &if d == proj.here { "/".into() } else { proj.rel(&d) }), c(GRAY, &format!("· {} archivos", f.len()))));
            // una carpeta concreta: todos los nombres; el proyecto entero (o muchas cosas): resumen compacto
            if d != proj.here && f.len() <= 400 { return Ok(clip(&f.iter().map(|p| proj.rel(p)).collect::<Vec<_>>().join("\n"), 9000)); }
            Ok(clip(&compact_listing(proj, &f, 400), 9000))
        }
        "leer_archivo" => {
            let p = proj.resolve(s(a, "ruta"))?;
            if !p.is_file() { return Err(format!("No existe el archivo '{}'.", s(a, "ruta"))); }
            let t = read_text(&p).map_err(|e| format!("'{}' {e}", s(a, "ruta")))?;
            let lines: Vec<&str> = t.text.split('\n').collect();
            let d = a["desde"].as_i64().unwrap_or(1).max(1) as usize;
            let h = (a["hasta"].as_i64().map(|x| x as usize).unwrap_or(d + 399)).min(lines.len());
            act(&format!("Leído {} {}", c("1", &proj.rel(&p)), c(GRAY, &if d == 1 && h == lines.len() { format!("· {} líneas", lines.len()) } else { format!("· líneas {d}-{h} de {}", lines.len()) })));
            let mut out: Vec<String> = (d..=h).map(|i| format!("{:>5}→{}", i, lines[i - 1])).collect(); // → separa el número de la sangría real
            if h < lines.len() { out.push(format!("[Hay {} líneas: pide desde={} para seguir.]", lines.len(), h + 1)); }
            Ok(clip(&out.join("\n"), 9000))
        }
        "buscar_texto" => {
            let q = s(a, "texto").to_lowercase(); if q.is_empty() { return Err("Falta el texto a buscar.".into()); }
            let mut hits = vec![];
            'f: for f in proj.files(&proj.here.clone()) {
                if std::fs::metadata(&f).map_or(true, |m| m.len() > 1_048_576) { continue; }
                if let Ok(t) = read_text(&f) {
                    for (i, l) in t.text.split('\n').enumerate() {
                        if l.to_lowercase().contains(&q) { hits.push(format!("{}:{}: {}", proj.rel(&f), i + 1, l.trim())); if hits.len() >= 80 { break 'f; } }
                    }
                }
            }
            act(&format!("Buscado {} {}", c("1", &format!("\"{}\"", s(a, "texto"))), c(GRAY, &format!("· {} resultados", hits.len()))));
            Ok(if hits.is_empty() { "Sin resultados.".into() } else { clip(&hits.join("\n"), 9000) })
        }
        "editar_archivo" => {
            let p = proj.resolve(s(a, "ruta"))?;
            if !p.is_file() { return Err(format!("No existe '{}'. Para crearlo usa escribir_archivo.", s(a, "ruta"))); }
            let old = read_text(&p)?;
            let find = s(a, "buscar").replace("\r\n", "\n"); let repl = s(a, "reemplazar").replace("\r\n", "\n");
            if find.is_empty() { return Err("El texto a buscar está vacío.".into()); }
            let new = match old.text.find(&find) {
                Some(k) => {
                    if old.text[k + 1..].contains(&find) { return Err("El texto a buscar aparece varias veces: incluye más líneas alrededor para que sea único.".into()); }
                    format!("{}{}{}", &old.text[..k], repl, &old.text[k + find.len()..])
                }
                // no está tal cual: se prueba sin números de línea y sin tener en cuenta la sangría
                None => fuzzy_replace(&old.text, &find, &repl)?.ok_or(format!("El texto a buscar no aparece en {}. Vuelve a leer el archivo y copia el trozo exacto (sin los números de línea).", s(a, "ruta")))?,
            };
            act(&format!("{} {}", c("1;33", "Editar"), c("1", &proj.rel(&p)))); show_diff(&old.text, &new);
            approve(proj, "¿Aplicar este cambio?")?;
            save(proj, &p, &new, Some(&old))?; Ok(format!("Cambio aplicado en {}.", proj.rel(&p)))
        }
        "escribir_archivo" => {
            let p = proj.resolve(s(a, "ruta"))?; let exists = p.is_file();
            let old = if exists { Some(read_text(&p)?) } else { None };
            let new = s(a, "contenido").replace("\r\n", "\n");
            act(&format!("{} {}", c("1;33", if exists { "Reescribir" } else { "Crear" }), c("1", &proj.rel(&p))));
            show_diff(old.as_ref().map_or("", |o| o.text.as_str()), &new);
            approve(proj, if exists { "¿Reescribir el archivo?" } else { "¿Crear el archivo?" })?;
            save(proj, &p, &new, old.as_ref())?;
            Ok(format!("Guardado {} ({}).", proj.rel(&p), if exists { "modificado" } else { "creado" }))
        }
        "ejecutar_comando" => {
            let cmd = s(a, "comando"); if cmd.trim().is_empty() { return Err("Falta el comando.".into()); }
            act(&format!("{} {}", c("1;33", "Ejecutar"), c("1", cmd)));
            approve(proj, "¿Ejecutar este comando?")?;
            run_command(&proj.here, cmd)
        }
        _ => Err(format!("La herramienta '{name}' no existe.")),
    }
}
// Ejecuta un comando de PowerShell en la carpeta del proyecto (máximo 2 minutos, Esc para parar) y enseña las últimas líneas
fn run_command(dir: &Path, cmd: &str) -> Result<String, String> {
    use std::os::windows::process::CommandExt;
    let mut ch = Command::new("powershell.exe").args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", "-"])
        .current_dir(dir).creation_flags(0x08000000).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().map_err(|e| format!("No se ha podido ejecutar: {e}"))?;
    {
        let mut si = ch.stdin.take().unwrap();
        let _ = writeln!(si, "[Console]::OutputEncoding = [Text.Encoding]::UTF8; $ProgressPreference = 'SilentlyContinue'");
        let _ = writeln!(si, "{cmd}");
    }
    let mut so = ch.stdout.take().unwrap(); let mut se = ch.stderr.take().unwrap();
    let to = std::thread::spawn(move || { let mut b = vec![]; let _ = so.read_to_end(&mut b); b });
    let te = std::thread::spawn(move || { let mut b = vec![]; let _ = se.read_to_end(&mut b); b });
    let t0 = Instant::now(); let mut spin = Spin::start("ejecutando");
    let code = loop {
        if let Ok(Some(st)) = ch.try_wait() { break st.code().unwrap_or(-1); }
        if t0.elapsed() > Duration::from_secs(120) { let _ = ch.kill(); spin.stop(); return Ok("Error: el comando ha tardado más de 2 minutos y se ha parado.".into()); }
        if esc_pressed() { let _ = ch.kill(); spin.stop(); say(YEL, "  (comando parado)"); return Ok("El usuario ha parado el comando.".into()); }
        std::thread::sleep(Duration::from_millis(100));
    };
    spin.stop();
    let out = String::from_utf8_lossy(&to.join().unwrap_or_default()).trim().to_string();
    let err = String::from_utf8_lossy(&te.join().unwrap_or_default()).trim().to_string();
    let all = if err.is_empty() { out } else { format!("{out}\n[errores]\n{err}") };
    let lines: Vec<&str> = all.lines().collect();
    if lines.len() > 12 { say(GRAY, &format!("    … {} líneas antes", lines.len() - 12)); }
    for l in &lines[lines.len().saturating_sub(12)..] { println!("    {} {}", c(GRAY, "│"), c(GRAY, l)); }
    println!("    {}", c(if code == 0 { GRN } else { RED }, &format!("{} terminado con código {code}", if code == 0 { "✓" } else { "✗" })));
    Ok(clip(&format!("Código de salida: {code}\n{}", if all.is_empty() { "(sin salida)" } else { &all }), 6000))
}

// Código y documentos, uno a uno; el resto (imágenes, sonidos...) agrupado por carpeta para no gastar memoria
const TEXT_EXT: &[&str] = &["md", "txt", "js", "mjs", "cjs", "ts", "tsx", "jsx", "json", "py", "gd", "rs", "cs", "c", "h", "cpp", "hpp", "java", "kt", "go", "rb", "php",
    "lua", "html", "css", "scss", "ps1", "psm1", "bat", "cmd", "sh", "yml", "yaml", "toml", "ini", "cfg", "xml", "csv", "sql", "tscn", "tres", "godot", "shader", "gdshader", "vue", "svelte"];
// Lista de archivos compacta: código y documentos uno a uno; carpetas de recursos resumidas en una línea
fn compact_listing(proj: &Proj, files: &[PathBuf], max_lines: usize) -> String {
    use std::collections::BTreeMap;
    let mut lines: Vec<String> = vec![]; let mut groups: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let is_text = |p: &PathBuf| TEXT_EXT.contains(&p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default().as_str());
    // carpetas donde predominan los recursos: se agrupan enteras (p. ej. audio con una nota .txt por pista)
    let mut per_dir: BTreeMap<PathBuf, (usize, usize)> = BTreeMap::new();
    for p in files { let e = per_dir.entry(p.parent().map(Path::to_path_buf).unwrap_or_default()).or_default(); e.0 += 1; if is_text(p) { e.1 += 1; } }
    for p in files {
        let d = p.parent().map(Path::to_path_buf).unwrap_or_default();
        let (all, txt) = per_dir[&d];
        if is_text(p) && txt * 2 > all { lines.push(proj.rel(p)); }
        else { groups.entry(proj.rel(&d)).or_default().push(proj.rel(p)); }
    }
    for (dir, list) in groups {
        if list.len() <= 5 { lines.extend(list); continue; }
        let mut by: BTreeMap<String, usize> = BTreeMap::new();
        for f in &list { *by.entry(Path::new(f).extension().map(|e| format!(".{}", e.to_string_lossy().to_lowercase())).unwrap_or("(sin extensión)".into())).or_default() += 1; }
        let exts: Vec<String> = by.iter().map(|(e, n)| format!("{e} {n}")).collect();
        lines.push(format!("{}/ · {} archivos ({})", if dir.is_empty() { "." } else { &dir }, list.len(), exts.join(", ")));
    }
    lines.sort_by_key(|l| l.to_lowercase());
    let total = lines.len();
    if total > max_lines { lines.truncate(max_lines); lines.push(format!("(... y {} líneas más: usa listar_archivos con una carpeta)", total - max_lines)); }
    lines.join("\n")
}

// --- Contexto: lista de archivos y CLAUDE.md / AGENTS.md / USBRAIN.md / README.md ---
fn system_prompt(proj: &Proj) -> String {
    let files = proj.files(&proj.here);
    let mut notes = String::new(); let mut budget: usize = 12000;
    for n in CTX_FILES {
        if budget == 0 { break; }
        if let Ok(t) = read_text(&proj.here.join(n)) {
            let part: String = t.text.chars().take(budget).collect(); budget -= part.chars().count();
            notes += &format!("\n\n--- {n} ---\n{part}");
        }
    }
    // documentos de la raíz: es lo primero que hay que leer para entender el proyecto
    let docs: Vec<String> = files.iter().filter(|p| p.parent() == Some(proj.here.as_path()) && p.extension().map_or(false, |e| e.eq_ignore_ascii_case("md") || e.eq_ignore_ascii_case("txt"))).map(|p| proj.rel(p)).collect();
    format!("Eres USBrain, un agente de programación que trabaja en la terminal del usuario, en la carpeta \"{}\" (Windows, PowerShell). Hoy es {}.
Respondes SIEMPRE en castellano, de forma clara y directa.

Cómo trabajas:
- Usa las herramientas para mirar el proyecto. Antes de hablar de un archivo o cambiarlo, LÉELO. Nunca deduzcas lo que contiene un archivo por su nombre.
- Si te preguntan por el proyecto en general (resumen, estado, qué está hecho, qué falta), lee PRIMERO los documentos principales (README, ROADMAP, MVP, TODO, GDD, CHANGELOG...) y luego el código que haga falta para comprobarlo. No respondas solo con la lista de archivos.
- Las notas de abajo pueden estar desactualizadas: si lo que ves en los archivos las contradice, fíate de los archivos y avisa al usuario de la contradicción.
- Cuando des un dato importante, di de qué archivo lo sacas. Si no lo has comprobado, dilo (\"no lo he comprobado\") en vez de suponerlo.
- Tu memoria es limitada: lee lo necesario, por trozos si un archivo es largo (desde/hasta), y no vuelvas a leer lo que ya has leído.
- Para cambios pequeños usa editar_archivo (copia el trozo exacto del archivo en \"buscar\", sin los números de línea). Para archivos nuevos o reescrituras completas, escribir_archivo.
- Puedes ejecutar comandos (ejecutar_comando) para comprobar cosas: tests, compilar, git status...
- El usuario aprueba cada cambio y cada comando. Si rechaza algo, no insistas: pregunta.
- Haz la tarea entera paso a paso. Al terminar, resume qué has hecho y qué falta.
- Usa las rutas tal como salen en la lista de archivos, con / (por ejemplo ./test.ps1 o src/main.py), nunca con \\.

Documentos en la raíz del proyecto: {}

Archivos del proyecto ({}{} en total; el código y los documentos uno a uno, imágenes, sonidos y demás agrupados por carpeta):
{}{}",
        proj.here.display(), today(), if docs.is_empty() { "(ninguno)".into() } else { docs.join(", ") },
        files.len(), if files.len() >= 2000 { "+" } else { "" }, compact_listing(proj, &files, 200),
        if notes.is_empty() { String::new() } else { format!("\n\nNotas del proyecto (síguelas, pero comprueba si están al día):{notes}") })
}

// --- Respuesta en pantalla: palabra a palabra, con ● y un poco de formato (negrita, `código`, listas, títulos) ---
// Texto que el modelo a veces copia del formato interno del motor: no se muestra ni se guarda
const ECHO: &[&str] = &["(Made a function call", "Received results of function call", "</think>", "<think>"];
struct Printer { line: String, live: bool, any: bool, star: bool, bold: bool, code: bool, block: bool }
impl Printer {
    // Impresora vacía
    fn new() -> Self { Printer { line: String::new(), live: false, any: false, star: false, bold: false, code: false, block: false } }
    // Recibe un trozo de la respuesta y lo pinta en cuanto sabe cómo empieza cada línea
    fn push(&mut self, piece: &str) {
        for ch in piece.chars() {
            if ch == '\r' { continue; }
            if ch == '\n' { self.end_line(); continue; }
            if self.live { self.emit(ch); continue; }
            self.line.push(ch);
            let t = self.line.trim_start();
            if t.is_empty() { continue; }
            // se espera a ver cómo empieza la línea antes de pintarla
            let hold = ECHO.iter().any(|e| e.starts_with(t) || t.starts_with(e)) || "```".starts_with(t) || t.starts_with("```")
                || t == "-" || t == "*" || t.trim_start_matches('#').is_empty();
            if !hold { self.start_line(); }
        }
        flush();
    }
    // Empieza a pintar una línea: ● en la primera, títulos en cian y viñetas •
    fn start_line(&mut self) {
        if !self.any { println!(); print!("{} ", c(CYAN, "●")); self.any = true; } else { print!("  "); }
        let lead = self.line.len() - self.line.trim_start().len();
        let mut t: String = self.line.trim_start().to_string();
        print!("{}", &self.line[..lead]);
        self.live = true;
        if self.block { print!("\x1b[32m{t}"); return; }
        if t.starts_with('#') { t = t.trim_start_matches('#').trim_start().to_string(); print!("\x1b[1;36m"); }
        else if t.starts_with("- ") || t.starts_with("* ") { print!("{} ", c(CYAN, "•")); t = t[2..].to_string(); }
        for ch in t.chars() { self.emit(ch); }
    }
    // Pinta un carácter aplicando **negrita** y `código`
    fn emit(&mut self, ch: char) {
        if self.block { print!("{ch}"); return; }
        if self.star && ch != '*' { print!("*"); self.star = false; }
        match ch {
            '*' => { if self.star { self.star = false; self.bold = !self.bold; print!("{}", if self.bold { "\x1b[1m" } else { "\x1b[22m" }); } else { self.star = true; } }
            '`' => { self.code = !self.code; print!("{}", if self.code { "\x1b[36m" } else { "\x1b[39m" }); }
            _ => print!("{ch}"),
        }
    }
    // Termina la línea; si era eco del motor o una marca de bloque ``` no se pinta
    fn end_line(&mut self) {
        if !self.live {
            let t = self.line.trim_start().to_string();
            if ECHO.iter().any(|e| t.starts_with(e)) { self.line.clear(); return; }
            if t.starts_with("```") { self.block = !self.block; self.line.clear(); return; }
            if t.is_empty() { if self.any { println!(); } self.line.clear(); return; }
            self.start_line();
        }
        if self.star { print!("*"); }
        print!("\x1b[0m"); println!();
        self.line.clear(); self.live = false; self.star = false; self.bold = false; self.code = false;
    }
    // Termina lo que quede pendiente al acabar la respuesta
    fn finish(&mut self) { if self.live || !self.line.trim().is_empty() { self.end_line(); } flush(); }
}
// Texto final de la respuesta, sin el razonamiento ni los ecos del motor
fn clean_reply(t: &str) -> String {
    let t = match t.rfind("</think>") { Some(k) => &t[k + 8..], None => t };
    t.lines().filter(|l| !ECHO.iter().any(|e| l.trim_start().starts_with(e))).collect::<Vec<_>>().join("\n").trim().to_string()
}
// "ruta" de unos argumentos JSON que aún están llegando a trozos
fn partial_field(args: &str, k: &str) -> Option<String> {
    let i = args.find(&format!("\"{k}\""))? + k.len() + 2;
    let rest = &args[i..]; let q = rest.find('"')? + 1; let rest = &rest[q..];
    Some(rest.split('"').next().unwrap_or("").replace("\\\\", "/").replace('\\', "/"))
}
// Texto del indicador mientras el modelo prepara una herramienta
fn describe(name: &str, args: &str) -> String {
    let r = partial_field(args, "ruta").filter(|x| !x.is_empty());
    match name {
        "escribir_archivo" => format!("escribiendo {} ({} caracteres)", r.unwrap_or("un archivo".into()), miles(args.len() as i64)),
        "editar_archivo" => format!("preparando un cambio en {}", r.unwrap_or("un archivo".into())),
        "ejecutar_comando" => "preparando un comando".into(),
        "leer_archivo" => format!("va a leer {}", r.unwrap_or("un archivo".into())),
        "buscar_texto" => "va a buscar".into(),
        _ => "preparando una acción".into(),
    }
}

// KoboldCpp enseña al modelo sus llamadas anteriores como "(Made a function call X to NOMBRE with arguments={...})"
// y algunos modelos (Qwen3-Coder) copian ese texto en vez de llamar de verdad: se convierte en una llamada real
fn echo_calls(text: &str) -> Vec<Value> {
    text.split("(Made a function call").skip(1).filter_map(|part| {
        let rest = &part[part.find(" to ")? + 4..];
        let w = rest.find(" with arguments=")?;
        let args = serde_json::Deserializer::from_str(&rest[w + 16..]).into_iter::<Value>().next()?.ok()?;
        Some(json!({ "id": "", "type": "function", "function": { "name": rest[..w].trim(), "arguments": args.to_string() } }))
    }).collect()
}

// --- Conversación con el modelo: palabra a palabra, Esc para parar ---
struct Reply { text: String, calls: Vec<Value>, stopped: bool }
// Una petición al modelo con streaming: pinta el texto, acumula las llamadas a herramientas y permite parar con Esc
fn chat_once(msgs: &[Value], think: bool, thinker: bool) -> Result<Reply, String> {
    let mut m = msgs.to_vec();
    if !think && thinker { m.push(json!({ "role": "assistant", "content": "<think>\n\n</think>\n\n" })); }
    let body = json!({ "messages": m, "tools": tools(), "tool_choice": "auto", "stream": true, "max_tokens": 8192, "temperature": 0.3 });
    let mut spin = Spin::start(if think && thinker { "razonando" } else { "pensando" });
    // La petición va en otro hilo y manda las líneas por un canal: mientras el modelo lee o decide no llega nada,
    // y así este bucle puede seguir mirando Esc. Al parar se abandona el hilo (acaba solo cuando el motor termina).
    let (tx, rx) = std::sync::mpsc::channel::<Result<String, String>>();
    let req = body.to_string();
    std::thread::spawn(move || match agent(600).post(&format!("{K}/v1/chat/completions")).set("Content-Type", "application/json").send_string(&req) {
        Err(e) => { let _ = tx.send(Err(match e { ureq::Error::Status(code, r) => format!("El modelo ha respondido con un error ({code}): {}", r.into_string().unwrap_or_default()), e => format!("No se puede hablar con el modelo: {e}") })); }
        Ok(resp) => for line in BufReader::new(resp.into_reader()).lines() { let Ok(l) = line else { break }; if tx.send(Ok(l)).is_err() { break; } },
    });
    let mut text = String::new(); let mut calls: Vec<Value> = vec![]; let mut thinking = false; let mut stopped = false;
    let mut pr = Printer::new(); let mut pending = String::new();
    loop {
        if esc_pressed() { spin.stop(); pr.finish(); let _ = agent(2).post(&format!("{K}/api/extra/abort")).call(); stopped = true; say(YEL, "  (parado)"); break; }
        let line = match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Ok(l)) => l,
            Ok(Err(e)) => { spin.stop(); return Err(e); }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => break, // fin de la respuesta
        };
        let Some(d) = line.strip_prefix("data:") else { continue }; let d = d.trim(); if d == "[DONE]" { continue; }
        let Ok(j) = serde_json::from_str::<Value>(d) else { continue }; let dl = &j["choices"][0]["delta"];
        if let Some(piece) = dl["content"].as_str() {
            text.push_str(piece);
            if text.contains("<think>") && !text.contains("</think>") { thinking = true; spin.set("razonando".into()); continue; }
            let mut piece = piece.to_string();
            if thinking { thinking = false; piece = text.split("</think>").nth(1).unwrap_or("").to_string(); }
            if spin.running() && piece.trim().is_empty() { pending.push_str(&piece); continue; }
            spin.stop(); pr.push(&(std::mem::take(&mut pending) + &piece));
        }
        for tc in dl["tool_calls"].as_array().cloned().unwrap_or_default() {
            if !spin.running() { pr.finish(); spin = Spin::start("preparando una acción"); }
            let i = tc["index"].as_u64().map(|x| x as usize).unwrap_or(calls.len());
            while calls.len() <= i { calls.push(json!({ "id": "", "type": "function", "function": { "name": "", "arguments": "" } })); }
            let cl = &mut calls[i];
            if let Some(id) = tc["id"].as_str() { if !id.is_empty() { cl["id"] = json!(id); } }
            if let Some(n) = tc["function"]["name"].as_str() { let v = format!("{}{n}", cl["function"]["name"].as_str().unwrap_or("")); cl["function"]["name"] = json!(v); }
            if let Some(a) = tc["function"]["arguments"].as_str() { let v = format!("{}{a}", cl["function"]["arguments"].as_str().unwrap_or("")); cl["function"]["arguments"] = json!(v); }
            spin.set(describe(s(&cl["function"], "name"), s(&cl["function"], "arguments")));
        }
    }
    spin.stop(); pr.finish();
    if stopped { calls.clear(); } // una acción a medias no se ejecuta
    if calls.is_empty() && !stopped { calls = echo_calls(&text); }
    let text = clean_reply(&text);
    let mut n = 0;
    let calls = calls.into_iter().filter(|c| !s(&c["function"], "name").is_empty()).map(|mut c| { n += 1; if s(&c, "id").is_empty() { c["id"] = json!(format!("call{}{n}", stamp().replace('-', ""))); } c }).collect();
    Ok(Reply { text, calls, stopped })
}
// Un turno completo: llama al modelo, ejecuta sus herramientas y repite hasta que responda sin herramientas (máximo 30 pasos)
// Devuelve la memoria usada al terminar (tokens), para la línea de estado
fn turn(proj: &mut Proj, msgs: &mut Vec<Value>, prompt: &str, think: bool, thinker: bool, max: i64) -> Result<i64, String> {
    msgs.push(json!({ "role": "user", "content": prompt }));
    let t0 = Instant::now(); let mut used = 0; let mut nudges = 0;
    for _ in 0..30 {
        let r = chat_once(msgs, think, thinker)?;
        // respuesta vacía justo después de usar una herramienta: el modelo se ha quedado a medias; se le anima a seguir (2 veces como mucho)
        if r.text.is_empty() && r.calls.is_empty() && !r.stopped && nudges < 2 && msgs.last().map_or(false, |m| m["role"] == "tool") {
            nudges += 1;
            msgs.push(json!({ "role": "user", "content": "Sigue con la tarea. Si algo ha fallado, inténtalo de otra forma. Si ya has terminado, resume en 2-4 líneas qué has hecho." }));
            continue;
        }
        let mut am = json!({ "role": "assistant", "content": r.text });
        if !r.calls.is_empty() { am["tool_calls"] = json!(r.calls); }
        msgs.push(am);
        if r.calls.is_empty() || r.stopped { break; }
        for call in &r.calls {
            let name = s(&call["function"], "name").to_string();
            let out = match serde_json::from_str::<Value>(s(&call["function"], "arguments")) {
                Err(_) => "Error: los argumentos no son JSON válido.".to_string(),
                Ok(a) => match run_tool(proj, &name, &fix_args(a)) {
                    Ok(o) => o,
                    Err(e) if e.starts_with("El usuario") => e,
                    Err(e) => { println!("  {} {}", c(RED, "✗"), c(RED, &e)); format!("Error: {e}") }
                },
            };
            msgs.push(json!({ "role": "tool", "tool_call_id": call["id"], "content": out }));
        }
        used = mem_used();
        if used > max * 7 / 10 { // memoria casi llena: se vacían los resultados de herramientas antiguos
            let keep = msgs.len().saturating_sub(6); let mut n = 0;
            for m in msgs[1..keep].iter_mut() { if m["role"] == "tool" && s(m, "content").len() > 300 { m["content"] = json!("[resultado antiguo borrado para liberar memoria; vuelve a pedirlo si lo necesitas]"); n += 1; } }
            if n > 0 { say(GRAY, &format!("  (memoria al {}%: he vaciado {n} resultados antiguos)", used * 100 / max)); }
        }
    }
    // depuración: USBRAIN_DEBUG=archivo.json guarda la conversación tal cual la ve el modelo
    if let Ok(f) = std::env::var("USBRAIN_DEBUG") { let _ = std::fs::write(f, serde_json::to_string_pretty(&msgs).unwrap_or_default()); }
    // pie de la respuesta: velocidad y tiempo (la memoria va en la línea de estado, encima del ❯)
    let p = get_json(&format!("{K}/api/extra/perf"), 2).unwrap_or(json!({}));
    let u = p["last_input_count"].as_i64().unwrap_or(0) + p["last_token_count"].as_i64().unwrap_or(0); if u > 0 { used = u; }
    let speed = p["last_eval_speed"].as_f64().unwrap_or(0.0);
    say(GRAY, &format!("\n  {} tokens/s · {} s", format!("{speed:.1}").replace('.', ","), t0.elapsed().as_secs()));
    Ok(used)
}
// Línea de estado encima del ❯: memoria usada, modelo, permisos y razonar
fn status(name: &str, used: i64, max: i64, auto: bool, think: bool, thinker: bool) -> String {
    let pct = used * 100 / max.max(1);
    let col = if pct < 60 { GRN } else if pct < 85 { YEL } else { RED };
    let mut s = format!("  {} {} {}", c(col, &bar(pct, 10)), c(GRAY, &format!("memoria {pct} % de {} ·", miles(max))), c(CYAN, name));
    s += &if auto { format!(" {}", c(YEL, "· auto SÍ")) } else { c(GRAY, " · auto no") };
    if thinker { s += &if think { format!(" {}", c(YEL, "· think SÍ")) } else { c(GRAY, " · think no") }; }
    s
}
// Tokens usados en la última petición (lo leído más lo escrito)
fn mem_used() -> i64 { get_json(&format!("{K}/api/extra/perf"), 2).map(|p| p["last_input_count"].as_i64().unwrap_or(0) + p["last_token_count"].as_i64().unwrap_or(0)).unwrap_or(0) }
// modelos con modo de razonamiento (los "Instruct", como Qwen3-...-Instruct-2507 o Qwen3-Coder-...-Instruct, no razonan nunca)
fn is_thinker(name: &str) -> bool { let n = name.to_lowercase(); !n.contains("instruct") && ["qwen", "nemotron", "deepseek", "r1"].iter().any(|k| n.contains(k)) }
// Memoria (contexto) del modelo cargado, en tokens
fn max_ctx() -> i64 { get_json(&format!("{K}/api/extra/true_max_context_length"), 3).and_then(|v| v["value"].as_i64()).unwrap_or(16384) }
// Copia texto al portapapeles con clip.exe de Windows (en UTF-16 con BOM, para que no se rompan las tildes)
fn to_clipboard(t: &str) -> bool {
    let Ok(mut ch) = Command::new("clip").stdin(Stdio::piped()).stdout(Stdio::null()).spawn() else { return false };
    let bytes: Vec<u8> = [0xFF, 0xFE].into_iter().chain(t.encode_utf16().flat_map(|u| u.to_le_bytes())).collect();
    let ok = ch.stdin.take().map_or(false, |mut i| i.write_all(&bytes).is_ok());
    ch.wait().map_or(false, |s| s.success()) && ok
}
// Línea de la cabecera: etiqueta gris y valor
fn row(label: &str, value: &str) { println!("  {} {}", c(GRAY, &format!("{label:<9}")), value); }

// Arranque: argumentos, logo, elegir y levantar el modelo, y bucle de órdenes del usuario
fn main() {
    unsafe {
        SetConsoleOutputCP(65001);
        let h = GetStdHandle(-11); let mut m = 0; if GetConsoleMode(h, &mut m) != 0 { SetConsoleMode(h, m | 4); } // colores ANSI
        SetConsoleCtrlHandler(Some(on_ctrl), 1);
    }
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let (mut want, mut auto, mut words, mut print) = (String::new(), false, vec![], false);
    let mut it = argv.into_iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            // Comandos en inglés; los de castellano quedan como alias por costumbre
            "--model" | "-m" | "--modelo" => want = it.next().unwrap_or_default(),
            "--auto" => auto = true,
            "-p" | "--print" => print = true,
            "--version" | "-v" => { println!("usbrain {}", env!("CARGO_PKG_VERSION")); return; }
            "--context" | "--contexto" => { // depuración: lo que recibe el modelo al empezar
                let here = PathBuf::from(std::env::current_dir().unwrap_or_default().to_string_lossy().trim_start_matches(r"\\?\").to_string());
                let sp = system_prompt(&Proj { here, root: root(), auto: false, backup: None });
                println!("{sp}\n\n--- {} caracteres (≈ {} tokens)", sp.chars().count(), sp.chars().count() / 3);
                return;
            }
            "--help" | "-h" | "--ayuda" | "/?" => {
                println!("USBrain CLI: agente de terminal con el modelo local del pendrive.\n\n  usbrain [--model NOMBRE] [--auto] [\"orden inicial\"]\n  usbrain -p [--auto] \"tarea\"     (o la tarea por la entrada: Get-Content t.md | usbrain -p)\n\n  --model    parte del nombre del modelo (p. ej. nemotron o gemma). Si no, te deja elegirlo.\n  --auto     no pedir permiso para cambiar archivos ni ejecutar comandos.\n  -p         un solo encargo, sin colores ni preguntas, y sale (para que lo use Claude Code u otro programa).\n             Sin --auto no toca archivos. El modelo se queda cargado para el siguiente encargo.\n  --context  mostrar lo que recibe el modelo al empezar.\n  --version  mostrar la versión.\n\nTrabaja en la carpeta donde lo abres. Dentro: /help, /model, /new, /auto, /think, /exit. Esc para parar una respuesta.");
                return;
            }
            _ => words.push(a),
        }
    }
    let interactive = stdin_is_console();
    let here = std::env::current_dir().unwrap_or_default();
    let here = PathBuf::from(here.to_string_lossy().trim_start_matches(r"\\?\").to_string());
    let mut proj = Proj { here, root: root(), auto, backup: None };
    if print { PLAIN.store(true, Ordering::Relaxed); } else { banner(); }
    let mut name = match ensure_model(&want, interactive && !print, false) {
        Ok(n) => n,
        Err(e) if e.is_empty() => { say(GRAY, "  Hasta luego."); return; }
        Err(e) => { say(RED, &format!("  ✗ {e}")); std::process::exit(1) }
    };
    let mut max = max_ctx(); let mut thinker = is_thinker(&name); let mut think = false;
    // Modo -p: un encargo (de los argumentos o de la entrada) y fuera. El motor no se cierra: así el siguiente encargo no espera a cargarlo
    if print {
        let mut task = words.join(" ").trim().to_string();
        if task.is_empty() && !interactive { let _ = std::io::stdin().read_to_string(&mut task); }
        if task.trim().is_empty() { say(RED, "✗ Falta la tarea: usbrain -p \"qué hacer\""); std::process::exit(2) }
        let mut msgs = vec![json!({ "role": "system", "content": system_prompt(&proj) })];
        CHILD_PID.store(0, Ordering::SeqCst); // que Ctrl+C no cierre el motor
        if let Err(e) = turn(&mut proj, &mut msgs, task.trim(), false, thinker, max) { say(RED, &format!("✗ {e}")); std::process::exit(1) }
        return;
    }
    let nfiles = proj.files(&proj.here).len();
    let ctx: Vec<&str> = CTX_FILES.iter().copied().filter(|n| proj.here.join(n).is_file()).collect();
    row("carpeta", &format!("{} {}", c("1", &proj.here.display().to_string()), c(GRAY, &format!("· {}{} archivos", miles(nfiles as i64), if nfiles >= 2000 { "+" } else { "" }))));
    row("modelo", &format!("{} {}", c("1;36", &name), c(GRAY, &format!("· memoria {} tokens", miles(max)))));
    row("contexto", &if ctx.is_empty() { c(GRAY, "sin CLAUDE.md, AGENTS.md, USBRAIN.md ni README.md") } else { ctx.join(" · ") });
    row("permisos", &if proj.auto { c(YEL, "automático: no pregunta antes de cambiar archivos ni ejecutar comandos") } else { "pregunta antes de cambiar archivos o ejecutar comandos".into() });
    println!("\n  {}", c(GRAY, "/help · /model · /new · Esc para parar · /exit"));
    let mut msgs = vec![json!({ "role": "system", "content": system_prompt(&proj) })];
    let mut first = words.join(" ").trim().to_string();
    let fresh = |m: &Vec<Value>| s(&m[0], "content").chars().count() as i64 / 3; // memoria de una conversación vacía (≈ el system prompt)
    let mut used = fresh(&msgs);
    loop {
        println!("\n{}", status(&name, used, max, proj.auto, think, thinker));
        let q = if !first.is_empty() { let q = std::mem::take(&mut first); println!("{} {}", c("1;36", "❯"), c("1", &q)); q }
            else { print!("{} ", c("1;36", "❯")); flush(); read_line() };
        if q.is_empty() { continue; }
        let lower = q.to_lowercase();
        match lower.as_str() {
            "/exit" | "/quit" | "/salir" => break,
            "/new" | "/clear" | "/nuevo" => { msgs = vec![json!({ "role": "system", "content": system_prompt(&proj) })]; used = fresh(&msgs); say(GRAY, "  Conversación nueva."); continue; }
            "/auto" => { proj.auto = !proj.auto; say(YEL, &format!("  Modo automático: {}", if proj.auto { "SÍ (no pregunto)" } else { "NO (pido permiso)" })); continue; }
            "/think" | "/razonar" => { think = !think; say(YEL, &format!("  Razonar: {}{}", if think { "SÍ" } else { "NO" }, if thinker { "" } else { " (este modelo no razona: no cambia nada)" })); continue; }
            "/help" | "/ayuda" => {
                for (k, v) in [("/model", "cambiar de modelo (o /model gemma)"), ("/new", "empezar una conversación nueva"), ("/auto", "no pedir permiso (o volver a pedirlo)"),
                    ("/think", "que el modelo piense antes de responder (Nemotron; más lento)"), ("/claude", "copiar un resumen de la tarea para seguirla con Claude"), ("/exit", "terminar"), ("Esc", "parar la respuesta o el comando")] {
                    println!("  {} {}", c(CYAN, &format!("{k:<9}")), c(GRAY, v));
                }
                continue;
            }
            x if ["/model", "/modelo"].iter().any(|c| x == *c || x.starts_with(&format!("{c} "))) => {
                let w = q.split_once(' ').map_or("", |(_, r)| r).trim().to_string(); // lo que va tras el comando
                if w.is_empty() && !interactive { say(GRAY, "  Escribe /model seguido de parte del nombre, p. ej. /model gemma"); continue; }
                match ensure_model(&w, interactive, true) {
                    Ok(n) => { name = n; max = max_ctx(); thinker = is_thinker(&name); row("modelo", &format!("{} {}", c("1;36", &name), c(GRAY, &format!("· memoria {} tokens", miles(max))))); }
                    Err(e) if e.is_empty() => {}
                    Err(e) => say(RED, &format!("  ✗ {e}")),
                }
                continue;
            }
            // Pasar la tarea a Claude: el modelo local resume la conversación y queda copiado para pegarlo
            "/claude" => {
                if msgs.len() < 2 { say(GRAY, "  Aún no hay nada que pasar: cuéntame primero la tarea."); continue; }
                let mut m = msgs.clone();
                m.push(json!({ "role": "user", "content": "No uses herramientas. Escribe un traspaso para otro asistente que va a seguir esta tarea: objetivo, qué se ha hecho, archivos implicados, qué falta y dudas abiertas. Máximo 15 líneas, en castellano, sin saludos." }));
                match chat_once(&m, false, thinker) {
                    Ok(r) if !r.stopped && !r.text.trim().is_empty() => {
                        let t = format!("Sigo una tarea que empecé con un modelo local (usbrain). Traspaso:\n\n{}", r.text.trim());
                        if to_clipboard(&t) { say(GRN, "\n  ✓ Copiado: pégalo en Claude.") } else { say(YEL, "\n  No he podido copiarlo; cópialo de arriba.") }
                    }
                    Ok(_) => {}
                    Err(e) => say(RED, &format!("  ✗ {e}")),
                }
                continue;
            }
            x if x.starts_with('/') => { say(GRAY, "  Comando desconocido. Escribe /help."); continue; }
            _ => {}
        }
        match turn(&mut proj, &mut msgs, &q, think, thinker, max) { Ok(u) if u > 0 => used = u, Ok(_) => {}, Err(e) => say(RED, &format!("\n  ✗ {e}")) }
    }
    if CHILD_PID.load(Ordering::SeqCst) != 0 { say(GRAY, "  Cerrando el modelo..."); kill_started(); }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    // Pruebas: cargo test --release
    fn comprobaciones() {
        assert_eq!(unescape_ctl(".\test.ps1", false), r".\test.ps1");
        assert_eq!(unescape_ctl("a\nb", false), "a\nb");
        assert_eq!(unescape_ctl("src\nuevo.rs", true), r"src\nuevo.rs");
        assert_eq!(strip_quant("gemma-4-E4B-it-Q4_0.gguf"), "gemma-4-E4B-it");
        assert_eq!(strip_quant("Nemotron-3.5-Bolt-E4B-Q4_K_M.gguf"), "Nemotron-3.5-Bolt-E4B");
        assert_eq!(clean_reply("<think>x</think>\n\nHola\n(Made a function call c1 to a)\nAdiós"), "Hola\nAdiós");
        assert_eq!(miles(16384), "16.384"); assert_eq!(miles(999), "999"); assert_eq!(miles(1234567), "1.234.567");
        assert_eq!(bar(50, 10), "█████░░░░░");
        let pj = Proj { here: PathBuf::from(r"C:\p"), root: PathBuf::new(), auto: false, backup: None };
        let mut fs: Vec<PathBuf> = (0..30).map(|i| PathBuf::from(format!(r"C:\p\audio\se\s{i}.ogg"))).collect();
        fs.extend((0..10).map(|i| PathBuf::from(format!(r"C:\p\audio\se\s{i}.txt")))); // notas por pista: van al grupo
        fs.push(PathBuf::from(r"C:\p\js\main.js")); fs.push(PathBuf::from(r"C:\p\img\a.png")); fs.push(PathBuf::from(r"C:\p\MVP.md"));
        assert_eq!(compact_listing(&pj, &fs, 100), "audio/se/ · 40 archivos (.ogg 30, .txt 10)\nimg/a.png\njs/main.js\nMVP.md");
        let e = echo_calls("(Made a function call call_1655168 to leer_archivo with arguments={\"ruta\": \"ROADMAP.md\"})");
        assert_eq!((s(&e[0]["function"], "name"), s(&e[0]["function"], "arguments")), ("leer_archivo", r#"{"ruta":"ROADMAP.md"}"#));
        assert!(echo_calls("Hola, sin llamadas").is_empty());
        // el caso real de Qwen: 4 espacios en vez de 2
        let f = "function Get-Media($n) {\n  $suma = 0\n  foreach ($x in $n) { $suma += $x }\n  return $suma / ($n.Count + 1)\n}";
        let r = fuzzy_replace(f, "    $suma = 0\n    foreach ($x in $n) { $suma += $x }\n    return $suma / ($n.Count + 1)", "    $suma = 0\n    foreach ($x in $n) { $suma += $x }\n    return $suma / $n.Count").unwrap().unwrap();
        assert_eq!(r, "function Get-Media($n) {\n  $suma = 0\n  foreach ($x in $n) { $suma += $x }\n  return $suma / $n.Count\n}");
        // copió la vista numerada
        assert_eq!(fuzzy_replace(f, "    4→  return $suma / ($n.Count + 1)", "    4→  return 0").unwrap().unwrap().lines().nth(3), Some("  return 0"));
        assert_eq!(fuzzy_replace(f, "no existe", "x").unwrap(), None);
        assert!(fuzzy_replace("a\nb\na\nb", "  a\n  b", "c").is_err());
        // sangría relativa: un bloque de 4 en el modelo dentro de uno de 2 en el archivo
        assert_eq!(fuzzy_replace("if x {\n  y\n}", "    y", "    if z {\n        w\n    }").unwrap().unwrap(), "if x {\n  if z {\n    w\n  }\n}");
        assert!(is_thinker("Nemotron-3.5-Bolt-E4B-Q4_K_M") && is_thinker("Qwen3-4B-Q4_K_M") && !is_thinker("Qwen3-4B-Instruct-2507-Q4_0") && !is_thinker("Qwen3-Coder-30B-A3B-Instruct-UD-Q4_K_XL") && !is_thinker("gemma-4-E4B-it-Q4_0"));
        assert_eq!(partial_field(r#"{"ruta": "src/a.rs", "contenido": "x"#, "ruta").as_deref(), Some("src/a.rs"));
        assert_eq!(partial_field(r#"{"ruta": "src/a"#, "ruta").as_deref(), Some("src/a"));
        let p = Proj { here: PathBuf::from(r"C:\p\proj"), root: PathBuf::new(), auto: false, backup: None };
        assert!(p.resolve("src/a.rs").unwrap().ends_with(r"src\a.rs"));
        assert!(p.resolve("../otro/x").is_err());
        assert!(p.resolve("a/../../x").is_err());
        assert!(p.resolve(r"C:\Windows\x").is_err());
        assert!(p.resolve("a/../b").is_ok());
    }
}
