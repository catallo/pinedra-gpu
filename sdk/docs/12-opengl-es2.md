# Shaders: OpenGL ES 2.0 on the ES2 core

The other chapters are about the GPU's own core, the GL core, which has no shaders. Pinedra GPU can
also be built as a second core, the **ES2 core**, that runs a program for every pixel, with a driver
of its own: Mesa 21.3.9 with a Pinedra driver in it. This chapter is for programs that need shaders.

**It comes in a release of its own, not in the SDK.** The SDK's `core/` and `lib/` are the GL core and its
driver. The ES2 core and its driver are on the repository's
[Releases page](https://github.com/catallo/pinedra-gpu/releases) as `es2-` and a date: one zip with the core
for 125 and for 100 MHz, the driver's libraries (`lib/`), the start animation (`splash`) and the licences,
which you ship too. SDL2 and the rest of the runtime come from the SDK, version 0.5.84 or later. Pinedra
Collection has games on this core, and loads it for them.

## Which core

| | GL core | ES2 core |
|---|---|---|
| OpenGL | 1.x and ES 1.1, fixed function | ES 2.0, ES 1.1 and desktop 2.1 (GLSL ES 1.00, GLSL 1.20) |
| Library | `libGL.so.1` | `libEGL.so.1`, `libGLESv2.so.2`, `libGLESv1_CM.so.1`, `swrast_dri.so` |
| Without SDL | `pnd_gl_open` ([`05-driver-calls.md`](05-driver-calls.md)) | EGL |
| Multisampling | two samples a pixel | none |
| Largest texture | 2048 x 2048 | 4096 x 4096 |
| Texture units | 2 | 8 |
| Where to get it | in the SDK | a release of its own, `es2-...` |

One core is loaded at a time, and each driver refuses the other's core. If your engine has a
fixed-function renderer, use it on the GL core: that is the one the SDK is made for. The ES2 core is for
programs that have none.

## What the driver offers

`glGetString(GL_RENDERER)` says `Pinedra GPU ES2`, `GL_VERSION` `OpenGL ES 2.0 Mesa 21.3.9` (or
`OpenGL ES-CM 1.1`, `2.1`). There is no ES 3 and no OpenGL 3: asking for one gives no context.

| Limit | |
|---|---|
| Varyings | 8 vectors |
| Uniforms | 256 vectors in vertex shaders, 64 in fragment shaders |
| Vertex attributes | 16 |
| Textures | 8 in fragment shaders, none in vertex shaders |
| Texture and render target size | 4096 |
| Colour, depth, stencil | 8 bits a channel, 24, 8 |

- **Fragment shaders** compute with 24-bit floats (16 bits of mantissa) whatever precision they ask
  for: more than `mediump` asks for, less than a PC's `highp`. A hash or a noise function made of
  large numbers can look different. `glGetShaderPrecisionFormat` says 23 bits all the same.
- **A shader that doesn't fit fails to link**, and `glGetProgramInfoLog` says why: `pinedra cannot run
  this fragment shader: needs 26 registers`. The core has 16 registers for varyings and temporaries
  together. It has one level of loops whose count it doesn't know when it compiles: such a loop
  inside another doesn't link, loops with constant counts mostly do, as Mesa writes them out. Check
  the link status, and keep a simpler shader to fall back to.
- **Textures:** any size, cube maps, RGBA8888, BGRA8888, RGB565, RGBA4444 and RGBA5551, depth
  textures, S3TC (DXT1, 3 and 5), ETC1 and ASTC. No float textures. The compressed formats are
  decoded on the ARM as they are loaded and save no memory in the core. ASTC is slow to load: 0.6 to
  0.9 s for 1024 x 1024.
- **Render targets:** framebuffer objects, one colour attachment. Their depth and stencil stay from
  one use to the next.
- **Extensions of use to ports:** `GL_OES_standard_derivatives`, `GL_EXT_blend_minmax`,
  `GL_OES_element_index_uint`, `GL_OES_vertex_array_object`, `GL_OES_packed_depth_stencil`,
  `GL_EXT_texture_format_BGRA8888`, `GL_OES_get_program_binary`.
- **Not there:** 3D textures, depth written by a fragment shader (`GL_EXT_frag_depth`) and border
  colours (`GL_CLAMP_TO_BORDER`). The extension string doesn't name them.
- **On desktop 2.1** these three belong to OpenGL itself, so a program may use them without asking: a
  shader with a 3D texture or `gl_FragDepth` doesn't link, and a border clamps to the texture's edge.
  Occlusion queries are there with 0 bits: they count nothing.

## With SDL2

The runtime's SDL2 sees which core is loaded and makes the context through EGL on this one. The
program asks as on any other system:

```c
SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 2);
SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0);
SDL_Window *w = SDL_CreateWindow("game", 0, 0, 640, 480, SDL_WINDOW_OPENGL | SDL_WINDOW_FULLSCREEN);
SDL_GLContext c = SDL_GL_CreateContext(w);
const char *(*get_string)(GLenum) = SDL_GL_GetProcAddress("glGetString");
if (!c || !strstr(get_string(GL_VERSION), "OpenGL ES 2"))
    return no_shaders_here();
SDL_GL_SetSwapInterval(1);
```

- **Check `GL_VERSION`.** On the GL core SDL gives you that core's 1.x context whatever you asked for.
- **Take the functions from `SDL_GL_GetProcAddress`**, or link with `-lGLESv2` (`-lGLESv1_CM` for
  ES 1.1). Don't link with `-lGL`: that is the GL core's driver, and its functions don't reach this
  core. A desktop 2.1 program has no library to link and always takes the first way.
- Without a profile SDL asks for desktop OpenGL 2.1. ES 1.1 is `SDL_GL_CONTEXT_PROFILE_ES` with
  version 1.1.
- **Ask for the vertical sync** (`SDL_GL_SetSwapInterval(1)`). Without it, SDL's default, every frame is
  drawn into the framebuffer on the screen, and the picture tears.
- One context at a time. It is current on the thread that called `SDL_GL_MakeCurrent` last.
- A request for multisampling is ignored.
- SDL's 2D renderer works, by its "opengl" renderer. There is no "opengles2" one on this core either.
- Input and sound are as in [`04-sdl2.md`](04-sdl2.md).

## Without SDL

A pbuffer is the screen, and `eglSwapBuffers` shows it:

```c
EGLDisplay d = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
const EGLint want[] = { EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
                        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_DEPTH_SIZE, 24, EGL_NONE };
const EGLint size[] = { EGL_WIDTH, 640, EGL_HEIGHT, 480, EGL_NONE };
const EGLint es2[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
EGLConfig config;
EGLint n;

eglInitialize(d, NULL, NULL);
eglChooseConfig(d, want, &config, 1, &n);
EGLSurface screen = eglCreatePbufferSurface(d, config, size);
EGLContext context = eglCreateContext(d, config, EGL_NO_CONTEXT, es2);
eglMakeCurrent(d, screen, screen, context);
while (running) {
    draw();
    eglSwapBuffers(d, screen);
}
```

Every picture waits for one refresh of the screen. `eglSwapInterval` doesn't change that:
`PND_ES2_VSYNC=0` in the start script does (the picture then tears), or the driver's own call, found with
`dlsym(RTLD_DEFAULT, "pnd_es2_swap_interval")` once `eglInitialize` has loaded the driver
(`void pnd_es2_swap_interval(int refreshes)`).

When the player loads another core, the program is asked to end just as on the GL core: SIGTERM, 3
seconds, status 75 ([`05-driver-calls.md`](05-driver-calls.md), "When the player leaves"). A sound thread of your own asks
`int pnd_es2_core_gone(void)`, found the same way, in place of `pnd_gl_core_gone`.

## Less input delay

The three calls of the GL core's driver that let a game read its controller as late as possible are here too, with the
same arguments and meanings ([`05-driver-calls.md`](05-driver-calls.md), "Less input delay"). You find them with
`dlsym` once `eglInitialize` has loaded the driver. An older driver gives NULL.

```c
int (*wait_before)(uint32_t) = (int (*)(uint32_t))dlsym(RTLD_DEFAULT, "pnd_es2_wait_before_refresh");

while (running) {
    if (wait_before)
        wait_before(13000);                             /* 13 ms before the refresh, once a refresh */
    read_input();
    draw();
    eglSwapBuffers(display, surface);
}
```

`pnd_es2_refresh_info` and `pnd_es2_frame_info` are the other two. One thing differs: leave the vertical sync on here,
which is the default. Without it this driver draws into the picture that is on the screen.

**What changes while a program uses the wait.** With the vertical sync this driver shows every picture in turn, and a
picture that is finished early waits for its refresh behind the one before. That costs a refresh of delay, and it is
also what covers one slow frame. While your program calls `pnd_es2_wait_before_refresh`, the driver shows the newest
finished picture at each refresh instead. A picture is still shown whole, so nothing tears. But no picture waits in
reserve any more: a frame that misses its refresh is shown a refresh later, and the one before it stays on the screen
for two. Half a second after the program's last call, the driver shows the pictures in turn again. A program that
never calls it runs as before.

So the wait is the porter's choice, game by game. [`05-driver-calls.md`](05-driver-calls.md), "What it costs: no
frame in reserve", says where it fits, how to choose the time and how to count the late frames.

Measured on a MiSTer with ES2 core 1.1.0 at 125 MHz and a small program (4 ms of work, about 6 ms from the swap to
the finished picture, 60 frames a second), from reading the input to the refresh that shows it: 32 to 33 ms with the
vertical sync alone, 12.9 ms with the wait at 13 ms. With `PND_ES2_THREAD=1`: 49.7 ms, and 14.9 ms with the wait at
15 ms.

## The game's own lines in the OSD

Your game can have its own lines in MiSTer's OSD here too, options, actions and files to pick, from ES2 core
1.1.0 on. The file, the script and the variables are the same as on the GL core
([`08-shipping.md`](08-shipping.md), "The game's own lines in the OSD"). Only the two calls that read them while
the game runs have other names, and you find them with `dlsym` once `eglInitialize` has loaded the driver:

```c
int (*osd_value)(const char *) = (int (*)(const char *))dlsym(RTLD_DEFAULT, "pnd_es2_osd_value");
int (*osd_pressed)(const char *) = (int (*)(const char *))dlsym(RTLD_DEFAULT, "pnd_es2_osd_pressed");

int detail = osd_value ? osd_value("detail") : -1;      /* as pnd_gl_osd_value */
if (osd_pressed && osd_pressed("coin") == 1)            /* as pnd_gl_osd_pressed */
    insert_coin();
```

With an older driver `dlsym` gives NULL. On ES2 core 1.0.0 the lines don't show, your program gets every
option's first choice in its environment, and `pnd_es2_osd_value` returns -1.

## The start animation

On the GL core the driver plays Pinedra's start animation before a program's first picture. The ES2 core's
driver doesn't, so the ES2 release has the same animation as a program, `splash`. Put it beside the driver's
libraries and run it in your start script before your program, with the driver's environment already set:

```sh
./es2/splash
exec ./mygame
```

It takes about 7 seconds and a gamepad's button ends it early. Its corner says `core es2` with the core's
version, the core's clock and the driver's version. `PND_SPLASH` and `PND_SPLASH_TURN` work as on the GL core
([`06-environment.md`](06-environment.md)): with `PND_SPLASH=0` it returns at once, and without the variable it plays once after
each core load. It also returns at once, with status 1, when the ES2 core isn't loaded.

## Building the core and the driver

The release has both ready to ship. You need a build of your own to change them, or for the headers and
libraries that a program without SDL is compiled with. In a clone of github.com/catallo/pinedra-gpu, with Docker:

```sh
docker build -t pinedra-arm driver/docker
driver/es2/build.sh work          # the driver: work/es2/arm/lib/, a quarter of an hour the first time
```

The headers and the libraries to link with are in `work/es2/inst-arm/include` and
`work/es2/inst-arm/lib`. SDL2 has to know this core and its driver: with a driver you built, take the runtime
of the same clone (`ports/runtime/build.sh work`), with the release's the SDK's (0.5.84 or later). With an
older one the picture tears.

The core is the usual Quartus build with the macro `PND_ES2` in the project file, and `PND_CLK125` for
125 MHz (the repository's README, "Building the core"). The core has levels of its own, 10 now: the
driver uses only what the loaded core has, so a newer driver works on an older core, but slower.

On the card the driver's libraries go into a folder of their own, first in the library path:

```sh
#!/bin/sh
cd "$(dirname "$0")" || exit 1
export LD_LIBRARY_PATH="$PWD/es2:$PWD/lib" LIBGL_DRIVERS_PATH="$PWD/es2"
export EGL_PLATFORM=surfaceless LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=pinedra
exec ./mygame
```

`LIBGL_ALWAYS_SOFTWARE` is Mesa's way to this driver, it doesn't mean the CPU draws. If the ES2 core
isn't loaded, though, the CPU does draw: `GL_RENDERER` then says `softpipe`.

A daemon of your own that waits for the program before ([`08-shipping.md`](08-shipping.md), "Rules for your own
daemon") has to look for `swrast_dri.so` beside `libGL.so` in the processes' maps, as the
`sdk/standalone/launcher.sh` of the same clone does. The one of SDK 0.5.83 and before looks for
`libGL.so` only.

## What it costs

**The CPU is usually the limit here too.** Vertex shaders run on the ARM:

- Vertex shaders are compiled to NEON code, four vertices at a time, branches and loops too. What the
  compiler doesn't take (an array indexed in an unusual way, for example) is interpreted, which is much
  slower: `PND_ES2_DIRECT=2` then says `an interpreted shader`.
- A vertex that several triangles share is shaded once, also without indices. A large draw's vertices
  are shared out to both CPUs when the second one is free.
- Triangles, strips and fans have a fast path. Points, lines, flat shading, restarted strips and more
  than two clip planes go the long way through Mesa. `PND_ES2_DIRECT=2` says once why a draw does.
- Few large draws beat many small ones, as on the GL core. For games with many vertices
  `PND_ES2_THREAD=1` puts the driver on a thread of its own on the second CPU.

**In fragment shaders** the core works on quads of 2 x 2 pixels and starts an instruction for a quad
every two clocks, or every clock for one that computes only one or two components (level 8):

- **Instructions count.** One is a multiply-add of four components, a texture read, or a three-component
  `dot`.
- **Read textures at a varying's own coordinates** where you can: `texture2D(t, uv)` with `uv` as it
  comes from the vertex shader. The core fetches up to two such texels before the shader starts
  (level 7). Offsets and scales belong into the vertex shader.
- **Registers count.** A shader that needs at most 8, its varyings included, has twice as many quads
  in the core at a time, so texture reads are waited for less. Fewer varyings help.
- **Both sides of an `if` are computed**, and the condition chooses between the results. It saves nothing.
- **`discard`** has depth and stencil written after the shader instead of before. Leave it out of
  shaders for opaque surfaces.
- **Textures whose sides aren't powers of two** repeat by extra instructions at every pixel, in draws
  whose coordinates leave 0 to 1, and are drawn without mipmaps. Set `GL_CLAMP_TO_EDGE` where you
  don't need the repeat.
- **Cube maps** take about 50 clocks a quad.

For a sense of scale, measured on a MiSTer with the core at level 10 and 125 MHz: glmark2-es2 at
1920 x 1080 without vertical sync scores 83 to 85. With it Maldita Castilla runs at 60 fps, Celeste at 60
in the four rooms tried and at 37 to 38 on its title, and a replay in Neverball at 23 to 45, where the
CPU is the limit.

## Environment variables

Of the driver's variables in [`06-environment.md`](06-environment.md) the ES2 driver takes these: `PND_VSYNC`, `PND_HZ`,
`PND_VRR`, `PND_TV_GAME`, `PND_HDR`, `PND_CPU_MHZ`, `PND_PORTRAIT`, `PND_GONE_NOTE`, and three with a
difference:

- `PND_SAFE`: a 640 x 480 window isn't drawn reduced. Open the window at the reduced size (90 %:
  576 x 432), and the driver puts it into the middle of a 640 x 480 framebuffer.
- `PND_240P=1`: every second line is shown, but all 480 are drawn.
- `PND_HUD`: `1`, or `5` with more detail. There are no notices (`2`).

SDL's own, for input and sound, work as on the GL core. The rest are the GL driver's.

Its own begin with `PND_ES2_`. The ones a port may want:

| Variable | What |
|---|---|
| `PND_ES2_THREAD=1` | The driver on a thread of its own on the second CPU |
| `PND_USB_IRQ=0` / `1` | With `PND_ES2_THREAD=1`: `0` leaves the USB controller's interrupt on the first CPU, `1` keeps it on the second. By default the driver moves it to the second CPU while the first is full |
| `PND_ES2_VSYNC=N` | Refreshes a picture waits for, 0 to 4 (1 without it; 0: none, the picture tears). For programs without SDL: SDL sets the program's own interval |
| `PND_ES2_SCALER=1` | A frame that only enlarges one finished texture by a whole number, with the nearest filter, isn't drawn: the core's scaler shows the texture. Saves 3.4 ms at 640 x 360. The picture's size can change between such frames and drawn ones when MiSTer's video filter is on, or on the analog output |
| `PND_ES2_TILES=1` | Try direct writes of CPU texture data to tiled 2D textures. Off by default. |
| `PND_ES2_ASTC=0` | Don't offer ASTC, so that a program takes another format |
| `PND_ES2_DEBUG=1` | Print shaders, and formats that were refused |
| `PND_ES2_STATS=1` | A line for each picture, with the core's time for its last frame |
| `PND_ES2_SPRITES=1` | Try the NEON path for moving sprites. Off by default. |
| `PND_ES2_DIRECT=2` | Say once why a draw goes the long way |

[The driver's README](https://github.com/catallo/pinedra-gpu/blob/main/driver/es2/README.md) has all of
them, and its [specification](https://github.com/catallo/pinedra-gpu/blob/main/doc/SPEC_ES2.md) what the
core does. `pndreplay`, `PND_STATS` and `PND_FRAMELOG` ([`07-debugging.md`](07-debugging.md)) are for the GL driver.
