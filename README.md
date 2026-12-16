# Bare-Metal Odin and Immediate GUI in Raylib

Recently I watched a great presentation on the architecture of the Blink
Video Editor. One of its interesting aspects is the use of a GPU-based
immediate-mode UI combined with a hash cache system: the UI is repainted over
and over at 60 Hz, and the cache prevents repainting when nothing has
changed. This approach, similar to the UI inside a game engine, can offer
great advantages over traditional GUI libraries.

Blink is also written in Odin, a C-like programming language.

This repo contains a small Windows desktop app that shows a GPU-rendered user
interface staying smooth and responsive while ten CPU-heavy tasks run in
parallel in the background. It was written to experiment with
[immediate-mode UI](#immediate-mode-ui).

![The app running 10 heavy jobs: worker boxes turn orange while the UI stays at 60 FPS, then turn grey as each job finishes](img/main_ui.gif)

It is written in [Odin](https://odin-lang.org/) and uses
[raylib](https://www.raylib.com/) for drawing and
[raygui](https://github.com/raysan5/raygui) for the sliders and button.

## What you see

**Left panel: controls and execution monitor**

- **Wave Frequency / Wave Amplitude / Noise Level**: sliders that change the
  waves on the right in real time.
- **Animate Waveform**: a custom animated toggle switch that starts and stops
  the wave animation.
- **Run Heavy CPU Task x10**: starts one heavy job on each of the 10 worker
  threads. Clicking it again while they are busy queues more jobs.
- **Execution monitor**:
  - *UI Thread*: the process ID of the program.
  - *FPS*: frames per second. It stays at about 60 even while all workers
    are busy, which is the point of the demo.
  - *BG Thread: Ticker*: a counter increased every 250 ms by a separate
    background thread, showing that other threads keep running too.
  - *Workers*: the latest status, e.g. which worker finished and how long
    its job took.
  - **0–9**: one box per worker; orange while it is busy, grey while idle.

**Right panel: canvas**

20 sine waves, one per row, each in its own color and slightly different
frequency. They are redrawn every frame dot by dot (one dot per pixel), with
optional random noise, to give the GPU and the UI thread real work to do.

## How it works

The program uses three kinds of threads:

| Thread | Job |
|---|---|
| **Main (UI) thread** | Owns the window. Every frame it rebuilds the whole UI from scratch (immediate mode), reads any messages from the workers, and draws everything. |
| **10 worker threads** (`Heavy-0` … `Heavy-9`) | Sleep until a job arrives. Each job is a long calculation (300 million `sin`·`cos` steps) that keeps one CPU core at 100% for several seconds. Workers report *Started* and *Done* on a message channel. |
| **Ticker thread** | Increases a counter every 250 ms. |

The UI thread never waits for the workers: it only picks up messages that
are already there, so heavy background work cannot make the window stutter.
The calculation's result is meaningless; it exists only to keep the CPU busy.

Job duration depends on the machine. On a laptop it can vary a lot between
runs because of power settings and fast/efficient CPU cores. Change
`JOB_ITERATIONS` in `main.odin` to make jobs shorter or longer.

CPU usage per logical processor before, during and after one run of the 10
jobs (Intel i7-1370P: 6 P-cores with 2 threads each, 8 E-cores):

![CPU usage per logical processor over time, before, during and after the 10 jobs](img/cpu_usage.png)

## Immediate-mode UI

The interface is an *immediate-mode* UI: instead of creating widget objects
once and keeping them in sync with the data, the whole UI is described again
every frame. Each widget is a function call that draws itself and reads or
writes the program's variables directly, e.g.
`rl.GuiSliderBar(..., &a.freq, 1, 12)` edits `a.freq`. This keeps the UI
always in sync with the data, at the cost of redrawing everything every
frame and positioning widgets by hand.

## Branch `shaders-opengl`: drawing the waves with an OpenGL shader

On `main`, the CPU computes every dot of the waves itself (a `sin` plus a
random noise value) and calls `DrawRectangleV` once per dot. With 20 waves
of 100,000 dots that is 2 million calls per frame, and the UI drops to
about 4 FPS.

The [`shaders-opengl`](https://github.com/fabriziotappero/odin_raylib/tree/shaders-opengl) branch moves that work to
the GPU, and plots 20 waves of 100,000 dots each (2 million dots per frame). Once per frame, the CPU passes a few values to an OpenGL vertex
shader (frequency, amplitude, noise, phase, wave colors) and makes a single
`glDrawArrays(GL_POINTS, ...)` call for all the dots. The shader then
computes the position of every dot in parallel on the GPU, from the dot's
index alone, with the same formula as the CPU version. The CPU's share of
the plot becomes almost nothing, and the UI keeps running at 60 Hz:

| Dots per frame | CPU per dot (`main`) | GPU shader (`shaders-opengl`) |
|---|---|---|
| 20 × 1,000 | 2.7 ms per frame | 0.8 ms per frame |
| 20 × 100,000 | 279 ms per frame (~4 FPS) | 20–29 ms per frame |

(Measured with vsync off on an Intel i7-1370P with Iris Xe graphics.)

![The UI with 20 × 100,000 dots drawn by the GPU shader at 60 FPS](img/main_ui_opengl.png)

On that branch, `DRAW_WAVES_ON_GPU` in `main.odin` switches between the two
versions and `POINTS_PER_WAVE` sets the number of dots per wave. Far beyond 100,000
dots per wave the GPU becomes the limit, because thousands of dots land on
the same few pixels of each column.

In a real application it would make much more sense not to plot this much
data at 60 Hz in the first place:

- **Plot less often.** The rest of the UI can keep running at 60 Hz while
  the plot is only redrawn when its data changes, or at a lower rate, and
  otherwise reused from a cached texture (the same idea as Blink's cache).
- **Use a min/max algorithm.** A 500-pixel-wide plot can't show more than
  500 columns, so for each pixel column keep only the lowest and highest
  value of the samples that fall in it, and draw one vertical line between
  them. The result looks the same, but the drawing cost depends on the number
  of pixels instead of the number of samples.

## Building and running

Requirements: Windows 10 or later. Visual Studio is **not** needed.

### 1. Install the tools

Install the Odin compiler and MinGW with [Scoop](https://scoop.sh/). Odin is
in Scoop's official `versions` bucket, which has to be added first:

```powershell
scoop bucket add versions
scoop install versions/odin
scoop install mingw
```

Open a new terminal afterwards and check that `odin version` works.

MinGW is where the Windows import libraries in `libs\` come from (see
[Why no Visual Studio?](#why-no-visual-studio)). It also provides handy
tools such as `objdump` and `gdb`.

### 2. Build and run

```bat
build.bat    :: builds bin\odin_raylib.exe and copies the DLLs next to it
run.bat      :: builds, then starts the program
```

To give the program to someone else, copy the whole `bin\` folder: the
`.exe` needs `raylib.dll`, `raygui.dll` and `vcruntime140.dll` next to it.

The whole app is tiny: about 2.3 MB in total, and **the program itself is
only about 300 KB**.

| File in `bin\` | Size |
|---|---|
| `raylib_odin.exe` (the program) | 308 KB |
| `raylib.dll` | 1,770 KB |
| `vcruntime140.dll` | 172 KB |
| `raygui.dll` | 100 KB |
| **Total** | **2,350 KB (2.3 MB)** |

## Project layout

| Path | Contents |
|---|---|
| `main.odin` | The whole program |
| `build.bat`, `run.bat` | Build and run scripts |
| `libs\` | Files needed for building: Windows import libraries (`.lib`, taken from MinGW) and the three DLLs that get copied to `bin\` |
| `bin\` | Build output: the program and its DLLs |
| `img\` | Images used in this README |

### Why no Visual Studio?

Odin normally uses Microsoft's linker and libraries on Windows. This project
instead uses the linker bundled with Odin (`lld-link`) and the Windows
import libraries from MinGW, copied into `libs\`. Because that setup has no
Microsoft C runtime, the program is built with `-no-crt`. raylib and raygui
are linked as DLLs, and `sin`/`cos` come from Windows' built-in Universal
C Runtime. The comments at the top of `build.bat` and `main.odin` explain
the details.
