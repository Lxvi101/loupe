# Reading loupe output

## Text output (default)

```
Checkout · dark · iphone-small 375×667 · 88 ms · patch 3
  traits: compact/regular size class, idiom pad (device pad, window pad) · scale 2×, safe area top 20 bottom 0
  header  "Checkout"                         @16,64 343×41
  text    "2 items"                          @16,113 343×20
  button  "Apple Pay" #checkout.applePay     @16,560 343×50
  button  "Pay with card"                    @16,620 343×50
  field   "Card number" = ""                 @16,180 343×44
  issues (2):
    ⚠ button "Pay with card" extends past the bottom edge (y 620 + 50 > 667)
    ⚠ field "Card number" overlaps text "2 items"
  below the fold: 0
```

Header line: fixture, appearance, device and canvas size, render time, and the patch number when a reload patch
is active (no patch means the host runs the last full build).

`traits:` what loupe applied: horizontal/vertical size class, the trait idiom, display scale, safe area
top/bottom, Dynamic Type size. If a trait isn't what you expected (say, a regular width on a phone), the device
flag or the fixture is wrong, not the layout.

Element lines, in VoiceOver reading order:

| Part | Meaning |
|---|---|
| role | `button`, `link`, `header`, `text`, `image`, `field`, `switch`, `adjustable`, `search`, `element` |
| `"label"` | `accessibilityLabel`; what VoiceOver reads |
| `= "value"` | `accessibilityValue` (switch `"1"`/`"0"`, slider value, field text) |
| `#id` | `accessibilityIdentifier`, when set |
| `@x,y w×h` | frame in points on the canvas, origin top-left |

An element that contains its own children (a card that is one button) lists nested controls under it as
`inside "<card>": button "<label>"`.

## What to check

1. **Content:** every string you expect is there once, spelled right, in reading order.
2. **Bounds:** `x >= 0`, `x + w <= canvas width`; for fixed layouts `y + h <= canvas height`. Elements in scroll
   views may go below the fold.
3. **Safe area:** nothing interactive above the top inset or inside the bottom inset (62/34 on `iphone`).
4. **Spacing and alignment:** equal x for left-aligned items, consistent gaps between rows.
5. **Accessibility:** buttons and images have labels; decorative images are hidden; tap targets at least 44×44.
6. **Variants:** the same checks hold on `iphone-small`, `ipad`, `--dark`, large `--text-size`.

## PNG output

`--png <file>` writes a PNG of the canvas at the device's native scale (3× for iphone and iphone-max, 2× for
iphone-small and ipad; the `png:` line gives the pixel size), converted to and tagged sRGB on both backends
(`--color-space p3` keeps the simulator's wide gamut), `--png <dir>/` writes `<dir>/<Fixture>-<device>[-dark].png`. Read
the image when the question is visual: colors, contrast, images, corner radii, shadows, gradients. A PNG costs
far more context than the tree, so don't request one for every render.

## JSON output

`--json` prints one JSON object per render with the same fields (`fixture`, `device`, `traits`, `elements[]`
with `role`, `label`, `value`, `id`, `frame {x,y,w,h}`, `issues[]`, `ms`). Use it when a script compares renders;
for reading, the text form is shorter.

## Interacting

```sh
loupe act Login type "Email" "a@b.co" type "Password" "hunter2" tap "Sign in"
loupe act Feed swipe up
```

`act` renders the fixture, runs the steps in order, and prints the tree after the last step. A step that finds
nothing fails and lists what is on screen. Prefer labels that won't change with copy edits, or `#identifiers`
when the app sets them.

## Network and animation lines

```
  network (replay): replayed 2
  issues (1):
    ⚠ network: GET https://api.example.com/v1/feed not recorded; run with --network record
```

`network (<mode>):` counts what the fixture's requests did (replayed, recorded, live, stubbed). Misses and blocked
requests are issues. `still animating after 1.5 s (…)` is an issue too: the screen kept moving while loupe
fast-forwarded it.

`--frames 0,100,200` adds `frames: <path>-0.png, <path>-100.png, …` (a time in parentheses when a frame was
captured late); the tree is the last frame's.
