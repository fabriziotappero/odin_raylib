// Odin + raylib port of the Go version: a GPU-rendered immediate-mode UI that
// stays responsive while 10 CPU-heavy threads run in parallel.
//
// HOW TO RUN
// ----------
//
//	build.bat   (or run.bat to build and start it)
//
// WHAT IT DOES
// ------------
// Threads:
//   - Main thread: owns the window. Every frame the UI is rebuilt from scratch
//     (immediate mode), worker results are drained and everything is drawn.
//   - 10 worker threads ("Heavy-N"): wait for jobs on a shared semaphore; each
//     job is a long sin/cos sum. They report Started/Done messages on a result
//     channel.
//   - 1 background thread ("Ticker"): bumps a counter every 250 ms to show
//     that other threads stay responsive while the workers are busy.
//
// Screen layout:
//   - Left panel: sliders, a custom toggle switch and a button, plus an
//     execution monitor (FPS, background ticks, one busy/idle box per worker).
//   - Right panel: 20 animated sine waves, one per row, driven by the
//     frequency/amplitude sliders and the animate toggle.
//
// Notes on the build setup (see build.bat): the program is linked without a C
// runtime (-no-crt, -no-thread-local). That has three consequences here:
//   - math.sin/math.cos lower to CRT calls, so sin/cos are imported directly
//     from Windows' Universal CRT (ucrtbase.dll, part of Windows 10+, already
//     required by raygui.dll). The pure-Odin math.sincos also works but makes
//     the heavy jobs ~2.5x slower than Go.
//   - "thread-local" globals are shared, including the default temp allocator,
//     so every spawned thread gets its own context (see thread_context).
//   - Returning from main only ends the main thread, so main exits the process
//     explicitly, like Go does when main returns.
package main

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:thread"
import "core:time"
import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

NUM_WORKERS :: 10
// Iterations per heavy job. Raise or lower it to change how long the workers
// stay busy.
JOB_ITERATIONS :: 300_000_000
NUM_WAVES :: 20
// Dots drawn per wave each frame, spread evenly across the canvas width.
POINTS_PER_WAVE :: 100_000
// true: the GPU computes and draws all dots in one call (see draw_gpu_waves).
// false: the CPU computes every dot and calls DrawRectangleV for each one.
DRAW_WAVES_ON_GPU :: true
// Wave phase speed in radians/second. Above roughly pi * FPS the motion
// aliases and the waves appear to run backwards.
WAVE_SPEED :: 240.0
TAU :: math.TAU

SCREEN_W :: 1100
SCREEN_H :: 620
MARGIN :: 20 // outer margin and panel inner margin
LEFT_PANEL_W :: 500
TOGGLE_ANIM_TIME :: 1.0 / 12.0 // seconds for the toggle knob to slide across

TICKER_NAME :: "Ticker"
TICKER_INTERVAL :: 250 * time.Millisecond

// Font pixel sizes; each is rasterized once at startup (see load_fonts).
FONT_SMALL :: 20
FONT_BODY :: 22
FONT_TITLE :: 28

BG :: rl.Color{24, 27, 34, 255}
PANEL :: rl.Color{32, 36, 46, 255}
IDLE :: rl.Color{60, 65, 78, 255}
BASELINE :: rl.Color{45, 50, 62, 255}
SKYBLUE :: rl.Color{102, 191, 255, 255}
ORANGE :: rl.Color{255, 161, 0, 255}
GOLD :: rl.Color{255, 203, 0, 255}
LIME :: rl.Color{0, 158, 47, 255}
LIGHTGRAY :: rl.Color{200, 200, 200, 255}
WHITE :: rl.Color{255, 255, 255, 255}
BLACK :: rl.Color{0, 0, 0, 255}

// =====================================================================
// 1. HEAVY WORKER THREADS
// =====================================================================

Worker_Msg :: struct {
	id:   int,
	done: bool, // false = Started, true = Done
	name: string,
	ms:   f64,
}

Worker :: struct {
	id:   int,
	name: string,
	app:  ^App,
	sink: f64, // keeps the job's result alive so it isn't optimized away
}

foreign import ucrt "system:ucrtbase.lib"

@(default_calling_convention = "c")
foreign ucrt {
	sin :: proc(x: f64) -> f64 ---
	cos :: proc(x: f64) -> f64 ---
}

heavy_math_worker :: proc(w: ^Worker) {
	a := w.app
	for {
		sync.sema_wait(&a.jobs)
		if chan.is_closed(a.quit) {
			return
		}
		if !chan.send(a.results, Worker_Msg{id = w.id}) {
			return
		}

		start := time.tick_now()
		total := 0.0
		for i in 0 ..< JOB_ITERATIONS {
			x := f64(i)
			total += sin(x * 0.001) * cos(x * 0.002)
		}
		intrinsics.volatile_store(&w.sink, total)
		ms := f64(time.tick_since(start) / time.Microsecond) / 1000.0

		if !chan.send(a.results, Worker_Msg{id = w.id, done = true, name = w.name, ms = ms}) {
			return
		}
	}
}

// =====================================================================
// 2. BACKGROUND TICKER THREAD
// =====================================================================

background_ticker :: proc(a: ^App) {
	for {
		sync.atomic_add(&a.ticks, 1)
		if _, status := chan.recv_with_timeout(a.quit, TICKER_INTERVAL); status == .Closed {
			return
		}
	}
}

// Context for spawned threads. With -no-thread-local the default temp
// allocator is one global shared by all threads, and a thread started without
// an explicit context destroys it on exit. The threads here never need
// temporary memory, so any accidental use panics instead of racing.
thread_context :: proc() -> runtime.Context {
	ctx := context
	ctx.temp_allocator = mem.panic_allocator()
	return ctx
}

// =====================================================================
// 3. SMALL HELPERS (custom toggle widget, text, panels, gui style)
// =====================================================================

// toggle draws an animated on/off switch and flips on^ when clicked.
// anim holds the knob position (0 = off, 1 = on) between frames.
toggle :: proc(bounds: rl.Rectangle, on: ^bool, anim: ^f32, dt: f32) -> bool {
	clicked :=
		rl.IsMouseButtonReleased(.LEFT) && rl.CheckCollisionPointRec(rl.GetMousePosition(), bounds)
	if clicked {
		on^ = !on^
	}

	step := dt / TOGGLE_ANIM_TIME
	if on^ {
		anim^ = min(anim^ + step, 1)
	} else {
		anim^ = max(anim^ - step, 0)
	}

	col := LIME if on^ else IDLE
	radius := bounds.height / 2
	rl.DrawRectangleRounded(bounds, 1.0, 16, col)
	knob_x := bounds.x + radius + (bounds.width - 2 * radius) * anim^
	rl.DrawCircleV({knob_x, bounds.y + radius}, 9, WHITE)
	return clicked
}

// raylib's built-in font is an 8px bitmap that looks blocky when scaled, so
// a TTF is rasterized once per pixel size the UI uses and drawn 1:1.
Font_Key :: struct {
	size: i32,
	bold: bool,
}

Ui_Font :: struct {
	font:    rl.Font,
	spacing: f32,
	owned:   bool,
}

fonts: map[Font_Key]Ui_Font

find_font :: proc(names: ..string) -> string {
	dirs := []string {
		filepath.join({os.get_env("WINDIR", context.temp_allocator), "Fonts"}, context.temp_allocator) or_else "",
		"/usr/share/fonts/truetype/dejavu",
		"/System/Library/Fonts/Supplemental",
		"/Library/Fonts",
	}
	for dir in dirs {
		for name in names {
			p := filepath.join({dir, name}, context.temp_allocator) or_else ""
			if os.exists(p) {
				return p
			}
		}
	}
	return ""
}

// load_fonts must run after InitWindow (it uploads glyph atlases to the GPU).
// Falls back to raylib's default font if no system TTF is found.
load_fonts :: proc() {
	regular := find_font("segoeui.ttf", "DejaVuSans.ttf", "Arial.ttf")
	bold := find_font("segoeuib.ttf", "DejaVuSans-Bold.ttf", "Arial Bold.ttf")
	if bold == "" {
		bold = regular
	}
	for size in ([]i32{FONT_SMALL, FONT_BODY, FONT_TITLE}) {
		for is_bold in ([]bool{false, true}) {
			path := bold if is_bold else regular
			f := Ui_Font{font = rl.GetFontDefault(), spacing = f32(size) / 10}
			if path != "" {
				cpath := strings.clone_to_cstring(path, context.temp_allocator)
				if ttf := rl.LoadFontEx(cpath, size, nil, 0); rl.IsFontValid(ttf) {
					rl.SetTextureFilter(ttf.texture, .BILINEAR)
					f = Ui_Font{font = ttf, spacing = 0, owned = true}
				}
			}
			fonts[{size, is_bold}] = f
		}
	}
}

unload_fonts :: proc() {
	for _, f in fonts {
		if f.owned {
			rl.UnloadFont(f.font)
		}
	}
	delete(fonts)
}

get_font :: proc(size: i32, bold: bool) -> Ui_Font {
	if f, ok := fonts[{size, bold}]; ok {
		return f
	}
	return Ui_Font{font = rl.GetFontDefault(), spacing = f32(size) / 10}
}

draw_text :: proc(s: string, x, y: f32, size: i32, bold: bool, col: rl.Color) {
	f := get_font(size, bold)
	// Snap to whole pixels so glyphs map 1:1 onto the atlas and stay sharp.
	pos := rl.Vector2{math.round(x), math.round(y)}
	cs := strings.clone_to_cstring(s, context.temp_allocator)
	rl.DrawTextEx(f.font, cs, pos, f32(size), f.spacing, col)
}

text :: proc(s: string, x, y: f32, size: i32, col: rl.Color) {
	draw_text(s, x, y, size, false, col)
}

heading :: proc(s: string, x, y: f32, size: i32, col: rl.Color) {
	draw_text(s, x, y, size, true, col)
}

measure_text :: proc(s: string, size: i32) -> f32 {
	f := get_font(size, false)
	cs := strings.clone_to_cstring(s, context.temp_allocator)
	return rl.MeasureTextEx(f.font, cs, f32(size), f.spacing).x
}

// draw_panel fills a rounded panel and returns its content rect (inside the
// inner margin). Drawing is clipped to the panel until rl.EndScissorMode.
draw_panel :: proc(r: rl.Rectangle) -> rl.Rectangle {
	rl.DrawRectangleRounded(r, 20 / min(r.width, r.height), 16, PANEL)
	rl.BeginScissorMode(i32(r.x), i32(r.y), i32(r.width), i32(r.height))
	return {r.x + MARGIN, r.y + MARGIN, r.width - 2 * MARGIN, r.height - 2 * MARGIN}
}

style_color :: proc(c: rl.Color) -> i32 {
	return cast(i32)rl.ColorToInt(c)
}

set_style :: proc(control: rl.GuiControl, property: $P, value: i32) where intrinsics.type_is_enum(P) {
	rl.GuiSetStyle(control, i32(property), value)
}

// setup_gui_style gives raygui a dark theme matching the panel colors.
// Call after load_fonts.
setup_gui_style :: proc() {
	gui_font := get_font(FONT_BODY, false)
	rl.GuiSetFont(gui_font.font)
	set_style(.DEFAULT, rl.GuiDefaultProperty.TEXT_SIZE, FONT_BODY)
	set_style(.DEFAULT, rl.GuiDefaultProperty.TEXT_SPACING, i32(gui_font.spacing))
	set_style(.DEFAULT, rl.GuiDefaultProperty.BACKGROUND_COLOR, style_color(PANEL))
	set_style(.DEFAULT, rl.GuiDefaultProperty.LINE_COLOR, style_color(BASELINE))

	// Base properties set on DEFAULT propagate to every control.
	set_style(.DEFAULT, rl.GuiControlProperty.BORDER_COLOR_NORMAL, style_color({80, 86, 100, 255}))
	set_style(.DEFAULT, rl.GuiControlProperty.BASE_COLOR_NORMAL, style_color(IDLE))
	set_style(.DEFAULT, rl.GuiControlProperty.TEXT_COLOR_NORMAL, style_color(LIGHTGRAY))
	set_style(.DEFAULT, rl.GuiControlProperty.BORDER_COLOR_FOCUSED, style_color(SKYBLUE))
	set_style(.DEFAULT, rl.GuiControlProperty.BASE_COLOR_FOCUSED, style_color({75, 82, 98, 255}))
	set_style(.DEFAULT, rl.GuiControlProperty.TEXT_COLOR_FOCUSED, style_color(WHITE))
	set_style(.DEFAULT, rl.GuiControlProperty.BORDER_COLOR_PRESSED, style_color(SKYBLUE))
	set_style(.DEFAULT, rl.GuiControlProperty.BASE_COLOR_PRESSED, style_color(SKYBLUE))
	set_style(.DEFAULT, rl.GuiControlProperty.TEXT_COLOR_PRESSED, style_color(BLACK))

	// Slider fill uses the focused/pressed *text* colors; the value label to
	// the right of a slider uses LABEL text colors.
	set_style(.SLIDER, rl.GuiControlProperty.TEXT_COLOR_FOCUSED, style_color({150, 210, 255, 255}))
	set_style(.SLIDER, rl.GuiControlProperty.TEXT_COLOR_PRESSED, style_color(SKYBLUE))
	set_style(.LABEL, rl.GuiControlProperty.TEXT_COLOR_FOCUSED, style_color(WHITE))
	set_style(.LABEL, rl.GuiControlProperty.TEXT_COLOR_PRESSED, style_color(WHITE))
}

// =====================================================================
// 4. APP STATE + UI (runs on the main thread)
// =====================================================================

App :: struct {
	freq, amp:     f32,
	noise:         f32, // white-noise level, relative to the wave amplitude
	animate:       bool,
	toggle_anim:   f32,
	phase:         f32,
	fps:           f32,
	worker_status: string,
	pending_jobs:  int,
	worker_busy:   [NUM_WORKERS]bool,
	workers:       [NUM_WORKERS]Worker,

	jobs:          sync.Sema, // one post per queued job
	results:       chan.Chan(Worker_Msg),
	quit:          chan.Chan(bool), // never sent on; closing it signals shutdown
	ticks:         u64, // atomic
}

new_app :: proc() -> ^App {
	a := new(App)
	a.freq = 3.0
	a.amp = 65.0
	a.noise = 0.2
	a.animate = true
	a.toggle_anim = 1
	a.fps = 60
	set_worker_status(a, "Idle (click to run %d threads)", NUM_WORKERS)
	a.results, _ = chan.create(chan.Chan(Worker_Msg), 2 * NUM_WORKERS, context.allocator)
	a.quit, _ = chan.create(chan.Chan(bool), context.allocator)

	for &w, id in a.workers {
		w = Worker{id = id, name = fmt.aprintf("Heavy-%d", id), app = a}
		thread.create_and_start_with_poly_data(&w, heavy_math_worker, thread_context(), name = w.name)
	}
	thread.create_and_start_with_poly_data(a, background_ticker, thread_context(), name = TICKER_NAME)
	return a
}

// close stops the background thread and idle workers. Busy workers end when
// the process exits.
close :: proc(a: ^App) {
	chan.close(a.quit)
	chan.close(a.results)
	sync.sema_post(&a.jobs, NUM_WORKERS)
}

set_worker_status :: proc(a: ^App, format: string, args: ..any) {
	delete(a.worker_status)
	a.worker_status = fmt.aprintf(format, ..args)
}

drain_worker_messages :: proc(a: ^App) {
	for {
		msg, ok := chan.try_recv(a.results)
		if !ok {
			return
		}
		if !msg.done {
			a.worker_busy[msg.id] = true
			continue
		}
		a.worker_busy[msg.id] = false
		a.pending_jobs = max(a.pending_jobs - 1, 0)
		set_worker_status(a, "W%d (%s) done in %.1f ms", msg.id, msg.name, msg.ms)
	}
}

// submit_jobs queues one job per worker without blocking the UI thread.
submit_jobs :: proc(a: ^App) {
	sync.sema_post(&a.jobs, NUM_WORKERS)
	a.pending_jobs += NUM_WORKERS
	set_worker_status(a, "Crunching (%d jobs pending)...", a.pending_jobs)
}

controls_ui :: proc(a: ^App, r: rl.Rectangle, dt: f32) {
	c := draw_panel(r)
	defer rl.EndScissorMode()
	x, y, w := c.x, c.y, c.width

	heading("CUSTOM GPU WIDGETS", x, y, FONT_TITLE, SKYBLUE)
	y += FONT_TITLE + 12

	LABEL_H :: FONT_BODY + 4
	SLIDER_H :: 26
	slider_w := w - 80
	text("Wave Frequency", x, y, FONT_BODY, LIGHTGRAY)
	y += LABEL_H
	rl.GuiSliderBar({x, y, slider_w, SLIDER_H}, "", fmt.ctprintf("%.2f", a.freq), &a.freq, 1, 12)
	y += SLIDER_H + 6
	text("Wave Amplitude", x, y, FONT_BODY, LIGHTGRAY)
	y += LABEL_H
	rl.GuiSliderBar({x, y, slider_w, SLIDER_H}, "", fmt.ctprintf("%.2f", a.amp), &a.amp, 10, 120)
	y += SLIDER_H + 6
	text("Noise Level", x, y, FONT_BODY, LIGHTGRAY)
	y += LABEL_H
	rl.GuiSliderBar({x, y, slider_w, SLIDER_H}, "", fmt.ctprintf("%.2f", a.noise), &a.noise, 0, 1)
	y += SLIDER_H + 10

	toggle({x, y, 52, 26}, &a.animate, &a.toggle_anim, dt)
	text("Animate Waveform", x + 52 + 8, y + (26 - FONT_BODY) / 2, FONT_BODY, WHITE)
	y += 26 + 10

	if rl.GuiButton({x, y, w, 44}, fmt.ctprintf("Run Heavy CPU Task x%d", NUM_WORKERS)) {
		submit_jobs(a)
	}
	y += 44 + 10

	rl.DrawLineV({x, y}, {x + w, y}, BASELINE)
	y += 8

	LINE_H :: FONT_SMALL + 7
	heading("EXECUTION MONITOR", x, y, FONT_BODY, GOLD)
	y += LINE_H
	text(fmt.tprintf("UI Thread: main (PID %d)", os.get_pid()), x, y, FONT_SMALL, LIGHTGRAY)
	y += LINE_H
	text(fmt.tprintf("FPS: %.0f (Rendered on GPU)", a.fps), x, y, FONT_SMALL, LIME)
	y += LINE_H
	text(
		fmt.tprintf("BG Thread: %s | Ticks: %d", TICKER_NAME, sync.atomic_load(&a.ticks)),
		x,
		y,
		FONT_SMALL,
		LIGHTGRAY,
	)
	y += LINE_H
	text(fmt.tprintf("Workers: %s", a.worker_status), x, y, FONT_SMALL, ORANGE)
	y += LINE_H + 8

	BOX_W :: 36
	BOX_H :: 30
	BOX_GAP :: 6
	for busy, i in a.worker_busy {
		box := rl.Rectangle{x + f32(i) * (BOX_W + BOX_GAP), y, BOX_W, BOX_H}
		fill, fg := IDLE, LIGHTGRAY
		if busy {
			fill, fg = ORANGE, BLACK
		}
		rl.DrawRectangleRounded(box, 12.0 / BOX_H, 8, fill)
		label := fmt.tprint(i)
		tw := measure_text(label, FONT_SMALL)
		text(label, box.x + (BOX_W - tw) / 2, box.y + (BOX_H - FONT_SMALL) / 2, FONT_SMALL, fg)
	}
}

// =====================================================================
// GPU WAVES: all dots computed by a vertex shader, drawn in one call
// =====================================================================

// raylib has no call for "draw N points generated by a shader", so this one
// OpenGL 1.1 function is called directly (opengl32.dll is part of Windows).
foreign import opengl32 "system:opengl32.lib"

@(default_calling_convention = "system")
foreign opengl32 {
	glDrawArrays :: proc(mode: u32, first: i32, count: i32) ---
}

GL_POINTS :: 0x0000

// Runs once per dot. It has no input data: the dot's number (gl_VertexID) is
// enough to work out which wave it belongs to and where it goes, using the
// same formula as the CPU path in canvas_ui.
WAVES_VS :: `#version 330
uniform vec2  u_screen;    // screen size in pixels
uniform vec4  u_canvas;    // canvas x, y, width, height in pixels
uniform int   u_points;    // dots per wave
uniform int   u_waves;
uniform float u_freq;
uniform float u_phase;
uniform float u_row_amp;
uniform float u_noise_amp;
uniform float u_row_half;
uniform int   u_seed;      // changes every frame so the noise flickers
uniform vec4  u_colors[20];
out vec4 v_color;

// Integer hash (lowbias32) used as a cheap per-dot random number generator.
uint hash(uint x) {
	x ^= x >> 16u; x *= 0x7feb352du;
	x ^= x >> 15u; x *= 0x846ca68bu;
	x ^= x >> 16u;
	return x;
}

void main() {
	int w = gl_VertexID / u_points;
	int i = gl_VertexID - w * u_points;

	float px      = float(i) * (u_canvas.z / float(u_points - 1));
	float row_h   = u_canvas.w / float(u_waves);
	float mid_y   = u_canvas.y + row_h * (float(w) + 0.5);
	float w_freq  = u_freq * (1.0 + float(w) * 0.03);
	float w_phase = u_phase + float(w) * (6.28318530718 / float(u_waves));

	float r  = float(hash(uint(gl_VertexID) ^ (uint(u_seed) * 0x9e3779b9u)) >> 8u) / 16777216.0; // [0, 1)
	float py = sin(px * 0.05 * w_freq + w_phase) * u_row_amp + (r * 2.0 - 1.0) * u_noise_amp;
	py = mid_y + clamp(py, -u_row_half, u_row_half); // keep noisy peaks inside the wave's row

	vec2 pos = vec2(u_canvas.x + px, py);
	gl_Position = vec4(pos.x / u_screen.x * 2.0 - 1.0, 1.0 - pos.y / u_screen.y * 2.0, 0.0, 1.0);
	v_color = u_colors[w];
}
`

WAVES_FS :: `#version 330
in vec4 v_color;
out vec4 finalColor;
void main() { finalColor = v_color; }
`

Gpu_Waves :: struct {
	shader:      rl.Shader,
	vao:         u32, // empty vertex array; OpenGL 3.3 needs one bound to draw
	colors:      [NUM_WAVES][4]f32,
	seed:        i32,
	loc_screen:  i32,
	loc_canvas:  i32,
	loc_points:  i32,
	loc_waves:   i32,
	loc_freq:    i32,
	loc_phase:   i32,
	loc_row_amp: i32,
	loc_noise:   i32,
	loc_half:    i32,
	loc_seed:    i32,
	loc_colors:  i32,
}

gpu_waves: Gpu_Waves

// Must run after InitWindow (needs the OpenGL context).
load_gpu_waves :: proc() {
	g := &gpu_waves
	g.shader = rl.LoadShaderFromMemory(WAVES_VS, WAVES_FS)
	g.vao = rlgl.LoadVertexArray()
	g.loc_screen = rl.GetShaderLocation(g.shader, "u_screen")
	g.loc_canvas = rl.GetShaderLocation(g.shader, "u_canvas")
	g.loc_points = rl.GetShaderLocation(g.shader, "u_points")
	g.loc_waves = rl.GetShaderLocation(g.shader, "u_waves")
	g.loc_freq = rl.GetShaderLocation(g.shader, "u_freq")
	g.loc_phase = rl.GetShaderLocation(g.shader, "u_phase")
	g.loc_row_amp = rl.GetShaderLocation(g.shader, "u_row_amp")
	g.loc_noise = rl.GetShaderLocation(g.shader, "u_noise_amp")
	g.loc_half = rl.GetShaderLocation(g.shader, "u_row_half")
	g.loc_seed = rl.GetShaderLocation(g.shader, "u_seed")
	g.loc_colors = rl.GetShaderLocation(g.shader, "u_colors")
	for w in 0 ..< NUM_WAVES {
		c := rl.ColorFromHSV(f32(w) / NUM_WAVES * 360, 0.65, 1.0)
		g.colors[w] = {f32(c.r) / 255, f32(c.g) / 255, f32(c.b) / 255, f32(c.a) / 255}
	}
}

unload_gpu_waves :: proc() {
	rlgl.UnloadVertexArray(gpu_waves.vao)
	rl.UnloadShader(gpu_waves.shader)
}

draw_gpu_waves :: proc(a: ^App, canvas: rl.Rectangle, row_amp, noise_amp, row_half: f32) {
	g := &gpu_waves
	if !rl.IsShaderValid(g.shader) {
		return
	}
	// Send what raylib has queued so far (e.g. the baselines) to the GPU first,
	// so it ends up underneath the dots.
	rlgl.DrawRenderBatchActive()

	screen := [2]f32{f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())}
	rect := [4]f32{canvas.x, canvas.y, canvas.width, canvas.height}
	points, waves: i32 = POINTS_PER_WAVE, NUM_WAVES
	freq, phase, amp, noise, half := a.freq, a.phase, row_amp, noise_amp, row_half
	g.seed += 1
	rl.SetShaderValue(g.shader, g.loc_screen, &screen, .VEC2)
	rl.SetShaderValue(g.shader, g.loc_canvas, &rect, .VEC4)
	rl.SetShaderValue(g.shader, g.loc_points, &points, .INT)
	rl.SetShaderValue(g.shader, g.loc_waves, &waves, .INT)
	rl.SetShaderValue(g.shader, g.loc_freq, &freq, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_phase, &phase, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_row_amp, &amp, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_noise, &noise, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_half, &half, .FLOAT)
	rl.SetShaderValue(g.shader, g.loc_seed, &g.seed, .INT)
	rl.SetShaderValueV(g.shader, g.loc_colors, &g.colors, .VEC4, NUM_WAVES)

	rlgl.EnableShader(g.shader.id)
	rlgl.EnableVertexArray(g.vao)
	glDrawArrays(GL_POINTS, 0, NUM_WAVES * POINTS_PER_WAVE)
	// Hand the GPU state back to raylib.
	rlgl.DisableVertexArray()
	rlgl.DisableShader()
}

canvas_ui :: proc(a: ^App, r: rl.Rectangle) {
	c := draw_panel(r)
	defer rl.EndScissorMode()

	heading("CUSTOM GPU CANVAS", c.x, c.y, FONT_TITLE, SKYBLUE)
	top := c.y + FONT_TITLE + 8
	canvas := rl.Rectangle{c.x, top, c.width, c.y + c.height - top}

	row_h := canvas.height / NUM_WAVES
	row_half := row_h / 2 - 1
	// Scale the amplitude slider (max 120) so each wave stays inside its own row
	row_amp := (a.amp / 120) * row_half
	noise_amp := a.noise * row_amp
	DOT_SIZE :: 1 // pixels; tiny squares read as dots and are far cheaper than circles

	when DRAW_WAVES_ON_GPU {
		for w in 0 ..< NUM_WAVES {
			mid_y := canvas.y + row_h * (f32(w) + 0.5)
			rl.DrawLineV({canvas.x, mid_y}, {canvas.x + canvas.width, mid_y}, BASELINE)
		}
		draw_gpu_waves(a, canvas, row_amp, noise_amp, row_half)
		return
	}

	for w in 0 ..< NUM_WAVES {
		col := rl.ColorFromHSV(f32(w) / NUM_WAVES * 360, 0.65, 1.0)
		mid_y := canvas.y + row_h * (f32(w) + 0.5)
		rl.DrawLineV({canvas.x, mid_y}, {canvas.x + canvas.width, mid_y}, BASELINE)

		w_freq := a.freq * (1 + f32(w) * 0.03)
		w_phase := a.phase + f32(w) * (TAU / NUM_WAVES)
		step := canvas.width / (POINTS_PER_WAVE - 1)
		for i in 0 ..< POINTS_PER_WAVE {
			px := f32(i) * step
			py := f32(sin(f64(px * 0.05 * w_freq + w_phase))) * row_amp + (rand.float32() * 2 - 1) * noise_amp
			// Clamp so noisy peaks don't bleed into neighboring rows.
			py = mid_y + clamp(py, -row_half, row_half)
			rl.DrawRectangleV(
				{canvas.x + px - DOT_SIZE / 2.0, py - DOT_SIZE / 2.0},
				{DOT_SIZE, DOT_SIZE},
				col,
			)
		}
	}
}

frame :: proc(a: ^App) {
	defer free_all(context.temp_allocator)
	drain_worker_messages(a)

	dt := rl.GetFrameTime()
	if dt > 0 {
		a.fps = a.fps * 0.9 + (1 / dt) * 0.1
	}
	if a.animate {
		// Wrap to keep f32 precision; only sin(phase) is ever used.
		a.phase = f32(math.mod(f64(a.phase + dt * WAVE_SPEED), TAU))
	}

	sw, sh := f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
	left := rl.Rectangle{MARGIN, MARGIN, LEFT_PANEL_W, sh - 2 * MARGIN}
	right_x := left.x + left.width + MARGIN
	right := rl.Rectangle{right_x, MARGIN, sw - MARGIN - right_x, sh - 2 * MARGIN}

	rl.BeginDrawing()
	rl.ClearBackground(BG)
	controls_ui(a, left, dt)
	canvas_ui(a, right)
	rl.EndDrawing()
}

// =====================================================================
// 5. MAIN ENTRY POINT
// =====================================================================

run :: proc() {
	rl.SetTraceLogLevel(.WARNING)
	rl.SetConfigFlags({.MSAA_4X_HINT, .VSYNC_HINT, .WINDOW_RESIZABLE})
	rl.InitWindow(SCREEN_W, SCREEN_H, "Bare-Metal Odin + raylib (GPU)")
	defer rl.CloseWindow()
	rl.SetWindowPosition(100, 100)
	load_fonts()
	defer unload_fonts()
	setup_gui_style()
	load_gpu_waves()
	defer unload_gpu_waves()
	free_all(context.temp_allocator)

	a := new_app()
	defer close(a)

	// Continuous animation: one UI rebuild per frame.
	for !rl.WindowShouldClose() {
		frame(a)
	}
}

main :: proc() {
	run()
	// Busy workers would otherwise keep the process alive (see file header).
	os.exit(0)
}
