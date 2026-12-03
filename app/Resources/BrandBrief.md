# Guide: designing a brand and writing prompts for Atelier

> **For Claude:** I'm working on the app in this conversation and need brand art for it (logo mark, app icon,
> and sometimes posters or backgrounds). I generate the images myself in **Atelier**, a local image app on my
> Mac. Your job is to **come up with strong design ideas and write the prompts** I paste into Atelier.
> You don't generate images. Use this guide for how to think about the design and how to phrase prompts for
> the models I have. **Your final answer is just the prompts**, formatted as in "What to hand back".

---

## 1. Understand the app first

Before writing anything, work these out from the project (README, CLAUDE.md, design or art-direction docs,
colour variables in CSS/Theme files, existing icons). Only ask me about what you can't find:

- **What it is and who it's for.** One sentence.
- **Personality.** Three to five adjectives (e.g. calm, premium, night-lit, playful, editorial).
- **Palette.** The real hex codes the app already uses, and which colour is the hero.
- **The core idea.** The one object, gesture or moment the app is about.
- **Constraints.** Anything the project forbids (real teams, leagues, logos or trademarks; text in the
  icon; certain colours). Treat the project's own docs as hard rules.
- **Family.** Sibling apps it should resemble (shared palette, fonts, shapes), if any.

## 2. Think of the design before the prompt

Good marks come from one clear idea, not a pile of features:

1. **Find a double meaning.** Merge two things the app is about into one shape: a letter that is also an
   object, an object seen from a surprising angle, a gesture that becomes a symbol.
2. **Design the silhouette.** If it were a solid black shape, would it still be recognisable at 16–60 px?
   One bold shape beats three small ones.
3. **Limit colour.** One to three colours from the palette: a hero colour for the shape, a background,
   maybe one accent. Use the app's hex codes.
4. **Choose a style that fits the personality:** flat geometric, soft gradient, glossy 3D icon, line art,
   emblem or badge, mascot. Say it explicitly in the prompt.
5. **Give 3 genuinely different directions.** Different concepts, not three colourways of one idea.
6. **Stay original.** Never imitate an existing brand, team, mascot or a named living artist's style.

## 3. The models in Atelier

| Model (as named in Atelier's model picker) | Best for | Notes |
|---|---|---|
| **Z-Image Turbo · Logo** | Logo marks, emblems, badges | Flat marks on a plain background |
| **Z-Image Turbo · App Icons** | Polished, dimensional app-icon art | Glossy full-bleed icon art |
| **Qwen-Image 2.1 Turbo** | Exact text in images, precise colours and geometry, posters, layouts | Put any exact words in "quotes" |
| **Z-Image Turbo** | General art, backgrounds, photo-style scenes, quick drafts | Fast |

The Logo and App Icons presets apply their style automatically. **Never put LoRA trigger words
(e.g. `logoredmaf`, `ICREDM`, `ICONS`) in a prompt**: Z-Image is so good at text that it paints them into the
image as letters. Each image takes about 2.5–3 minutes. Square is 1024×1024; other sizes: Portrait 3:4, Landscape 4:3,
Wide 16:9, Tall 9:16.

## 4. How to write the prompt

These models read a prompt like a description of one finished image. Order matters: put what matters most first.

**Structure:**
`[the subject: what the shape is], [how it's built: style, line weight, material],
[colours with hex], [composition], [background], [what to leave out]`

**Do**
- Describe the shape concretely ("a heavy, narrow letter U whose two arms are goal posts"), not abstractly
  ("a logo representing kicking").
- Name colours with hex codes: `goal-post yellow #FAD157 on navy #0A1224`.
- For marks: `flat vector logo mark, bold simple silhouette, centered, generous margin, isolated on a pure
  flat white #FFFFFF background, no gradient, no vignette, no drop shadow`. A truly flat background lets
  Atelier's Remove Background cut the mark out cleanly; the Logo preset otherwise likes to add a soft grey
  vignette, which leaves a halo or loses thin parts of the mark.
- For icons: say the background colour and that it should fill the square: `full-bleed navy #0A1224 background,
  edge-to-edge artwork, no rounded frame, no border` (iOS rounds the corners itself; the App Icons preset
  otherwise tends to draw its own rounded tile).
- End with exclusions: `no text, no letters, no gradients` (whichever apply).
- Keep it to roughly 25–60 words. One subject per prompt.

**Don't**
- Don't ask for text inside a logo mark or icon (wordmarks are typeset in the app's font). If text is the
  point, as on posters, use **Qwen-Image 2.1 Turbo** and put the exact words in quotes.
- Don't stack several ideas in one prompt ("a ball and a phone and a trophy and a stadium").
- Don't use vague quality words alone ("beautiful, amazing logo"). Describe what makes it good.
- Don't reference real brands, teams, leagues or artists.

**Example — weak:** `cool logo for a football kicking game, modern, yellow`
**Example — strong:** `A heavy compressed letter U shaped like a football goal post: the two arms
are the uprights and a short stem below is the post, a soft glowing arc of a ball's flight passing between
the arms, goal-post yellow #FAD157 with amber #FFA82E highlights, flat vector logo mark, bold simple
silhouette, centered, generous margin, isolated on a pure flat white #FFFFFF background, no gradient,
no vignette, no text`

## 5. What to hand back

For **each direction** (3 for the logo mark, 2 for the app icon, plus extras only if asked), give:

```
Direction: [short name] — [one sentence on why it fits this app]
Model:     [exact model name from the table]
Size:      [Square / Portrait / Landscape / Wide / Tall]
Images:    4
Prompt:    [the prompt]
```

Then add one line on **how to judge the results**: what the best result should look like, and what to
reject (e.g. "reject any with extra shapes or text; it must read as a U and as goal posts at icon size").

If I come back with "the second one, but warmer" or similar, write a short **Edit** instruction instead of a
new prompt, for **Qwen-Image 2.1 Turbo** in Edit mode with the image attached
(e.g. `Make the yellow warmer, closer to #FFB547, and thicken the arc slightly. Keep everything else the same.`).
If a mark came out on a gradient or textured background, the fix is an Edit too:
`Replace the background with a pure flat white #FFFFFF background. Keep the logo exactly the same.`
